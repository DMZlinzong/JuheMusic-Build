# v138 笔记（2026-12-15）

## 需求（用户 00:20 真机实证 v137 后定版）
原话：「没有示意图 我怎么看位置，只有主页有应用
背景其他页面没有应用背景，设置背景单独做一个
浮窗，不要在设置里面这样显示。歌曲不加载封面。」
截图实证：设置页五滑杆无预览；首页背景生效但
歌曲行封面全透明占位、播放卡封面亦空。

## 施工（基于 ios-v137 045290f）
1. 背景设置独立浮窗（SettingsView.swift）：
   - 设置页只留「背景图」一行入口（未设置/已设置
     + chevron），点开 BackgroundSettingsSheet。
   - 浮窗顶部实时预览示意图：手机框比例
     （220×19.5:9），CustomBackgroundView 按
     previewScale=框宽/屏宽 缩放偏移与模糊，
     所见位置与全屏一致；叠示例标题+两行示例
     歌曲，示例字按图中心亮度档变色。
   - 下方选图+五滑杆+恢复默认，调参预览即时
     跟随（@Published 直连）。
2. 背景全页面应用：
   - 根层 ContentView ZStack 垫 CustomBackgroundView，
     三标签页+迷你卡+标签栏同图。
   - 独立呈示层各自挂同背景：推荐浮窗（v137 已有）、
     歌单页、歌单卡列表页、网易云盘页、下载页、
     设置页、队列浮窗；播放页设了自定义背景时
     同图同效果（罩子保白字），未设回封面虚化。
   - List 页 scrollContentBackground 隐藏，行底
     半透明（ThemedRowBackground，无图回系统行底），
     主要行文字挂 adaptiveBackgroundText 变色。
3. 封面不加载修复（根因见下）：
   - Song.resolvedCoverURL：http 升 https 后加载，
     行/播放卡/播放页背景/锁屏图/下载封面全走它。
   - Song(from:source:) 封面解析加宽：容器链逐层
     找直链键与 album/al/albuminfo 嵌套
     （picUrl/cover/mid/albummid…），QQ 专辑 mid
     拼 y.qq.com 图。
   - 酷狗封面落盘前升 https。
   - 统一 SongCoverView：占位不透明灰底+音符，
     替换六处行封面+播放卡。

## 封面根因（证据分级）
- 已离线验证（源码+ATS 配置）：网易 picUrl、QQ
  albumpic、酷狗 img 上游多回 http:// 明文，
  Info.plist ATS 只放行 login.user.kugou.com，
  AsyncImage 被系统静默挡下；QQ 搜索封面是代码
  拼的 https y.qq.com 故此前搜索页部分能出图，
  与截图互洽。占位 Color.secondary.opacity(0.2)
  在背景图上近乎全透明，放大「没加载」观感。
- 已离线验证（源码）：QQ 收藏 DissInfo 条目专辑
  在嵌套 album{mid}，旧解析只认顶层 albummid，
  收藏行 coverURL 恒 nil（截图 QQ 收藏行全空）。
- 仍是假设：三家图床 https 全通（y.qq.com 已实证
  可出图；music.126.net / imge.kugou.com https
  为公开口径），真机一验定音；个别条目上游本就
  无封面字段时显灰底音符占位，属正常。

## 离线验证
- 改动 11 文件括号 {}()[] 平衡与基线同级
  （KugouClient [] 差 2、MusicSourceAPI 既有差
  均为基线字符串字面量）。
- 残留 grep：无 song.coverURL 直加载、无半透明
  封面占位；v137 仅历史注释，标签 v138。
- 调用签名：SongCoverView 六处行+播放卡、
  themedRowBackground/adaptiveBackgroundText
  挂行、sheet 呈示、previewScale 默认 1 不影响
  既有 CustomBackgroundView 调用。
- 界面效果模拟器无用户图验不了，待真机。

## 真机验收
1. 盖装 v138，设置页标签 v138；背景图只剩一行
   入口，点开浮窗见预览示意图，拖五滑杆预览
   即时跟随，示例字随明暗变色。
2. 首页/推荐/搜索/歌单/下载/设置/播放页全是
   同一张背景，行底半透明、文字可读。
3. 收藏行、搜索行、播放卡、播放页封面正常
   出图；无封面的歌显灰底音符。
4. 回归：推荐三按钮、搜索三列、酷狗播放/
   歌单点开、下载、收藏/取消、歌词、探针隐藏。
