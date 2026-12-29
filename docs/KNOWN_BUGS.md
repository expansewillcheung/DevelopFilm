# 测试发现的问题

2026-12-30 在 `88761f9` 上整理，按影响排序。`main`（`0a37815`）没有逐条复测。

每条都有自动用例，标成“预期失败”，所以测试整体仍显示通过。修好以后：

- Swift：去掉用例里的 `knownBug(…) { }` 包装，只留里面的断言。不去掉的话，再次退步时不会报错。
- Rust：去掉 `#[ignore = "BUG-…"]`。

## 严重

| 编号 | 现象与复现 | 位置 | 用例 |
|---|---|---|---|
| F1 | 复制导入时 RAW 与 JPEG 各自编号。先导入 A 相机的 `DSC_0001.JPG`，再导入同一天 B 相机的 `DSC_0001.NEF` 和 `DSC_0001.JPG`：B 的 RAW 与 A 的 JPEG 配成一对，A 的照片在合并显示时消失；删除 B 的 RAW，A 的照片也会一起删掉。一批里多个文件夹各有同名的一对时，也会拆散 | `Imaging/Importer.swift` `copy()` | `testPairIsNotMixedWithAnotherPhoto` `testDeletingRawNeverRemovesAnotherCamerasPhoto` `testPairsFromManyFoldersInOneBatch` |
| L1 | 整批修改后撤销，马上重做：重做的内容还没读出来，整批编辑丢失 | `LibraryStore.swift` `restoreEdits` | `testImmediateRedoAfterUndo` |
| L2 | 连按两次 ⌘Z 撤销两批修改：两批写入同时进行，部分照片停在中间状态。与时机有关，不是每次出现。L1 与 L2 可以一起修：让 `restoreEdits` 排队执行 | 同上 | `testTwoBatchesUndoneInOrder` |

## 中等

| 编号 | 现象与复现 | 位置 | 用例 |
|---|---|---|---|
| F3 | 恢复备份后照片编号会复用，缩略图缓存却没清，新导入的照片可能显示另一张照片的缩略图 | `ThumbnailService.swift` `LibraryBackup.open` | `testRestoreDoesNotReuseCachedThumbnails` |
| O1 | 一个人物的照片全删掉后，再给别的脸取同一个名字，会归到看不见的旧人物，出现两个同名人物 | `core/src/catalog.rs` | `testAssigningNameOfVanishedPerson` |
| O2 | 合并显示时，从相簿或人物移出 RAW+JPEG，只移出了 RAW，JPEG 随即冒出来 | `core/src/catalog.rs` | `testRemovingPairFromAlbum` `testRemovingPairFromPerson` |
| L3 | 追色的分离色调染错颜色，橙色高光会偏黄绿。把 OkLab 的角度直接当成了界面色相 | `AutoAdjust.swift` | `testMatchedSplitToneHasTheRightHue` |
| N1 | JPEG/PNG 降噪开得很小（约 25 以下）时，噪点反而多约 28%。系统滤镜附带了锐化 | `RawDecoder.swift` | `testGentleNoiseReductionNeverAddsNoise` |

## 较轻

| 编号 | 现象与复现 | 位置 | 用例 |
|---|---|---|---|
| L5 | 重新导入同名、正在使用的 LUT，画布不更新 | `Renderer.swift` `EditSession.swift` | `testCanvasFollowsReimportedLUT` |
| O3 | “移出人物”撤销后不能重做 | `LibraryStore.swift` | `testRemoveFromPersonCanBeRedone` |
| F4 | 有日期在未来的备份时（例如时钟调错过），每日备份一直停到那一天，也没有提示 | `LibraryBackup.swift` | `testFutureDatedBackupDoesNotStopDailyBackup` |
| O5 | 几乎同一时刻连续两次写库，没有先后保证，撤销后照片仍可能留在废纸篓。间隔 1 毫秒以上时没有出现 | `LibraryStore.swift` `Catalog.swift` | `testImmediateUndoOfTrashWins` |
| F2 | 同一个文件只改了文件名大小写，再导入，图库里会有两条记录 | `Importer.swift` | `testCaseOnlyRenameIsStillTheSamePhoto` |
| O4 | 人物编号会复用，撤销“移出人物”可能把脸归给后来的另一个人 | `core/src/catalog.rs` | `core/tests/catalog_ops.rs` |

## 没有覆盖

- 批量自动美颜没有用真实人脸测过，追色也没有判断好不好看。
- 界面点按流程没有自动化。
- 本机缺 `egret-30mp` 这张大图样张，超大图片只测了另外两张。
