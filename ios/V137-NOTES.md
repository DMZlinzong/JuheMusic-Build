# v137 笔记（2026-12-14）

## 需求（用户 23:47 追加 + 23:48 定版）
- 「也增加个用户更换背景图」：参照安卓手机版口径——
  自定义背景位置、大小/模糊/罩子浓度全由用户调、
  可恢复默认；推荐浮窗与主页同背景同效果。
- 「文字随背景变化」：所有字按脚下背景明暗实时自动
  变色（亮底深字、暗底浅字），滑动时跟随。

## 施工（基于 ios-v136 9733f78，推荐三按钮+歌单
修复+探针隐藏未回退）
- `Views/SettingsView.swift`：
  - 设置页「背景图」段：PhotosPicker 选图；已选图后
    五滑杆（横向位置 ±200、纵向位置 ±200、大小
    1...3、模糊 0...30、罩子浓度 0...0.9）+ 恢复
    默认按钮；调参即时生效（@Published 直连视图）。
  - `BackgroundStore`：图片压长边 2048 存沙盒
    Documents/custom-background.jpg，参数存
    UserDefaults，冷启动恢复；不上传、不碰账号数据。
    默认罩子 0.45 保文字可读。
  - `CustomBackgroundView`：scaledToFill 铺满 →
    scaleEffect（模糊透边按 1+blur*0.01 额外放大）→
    offset → blur → 黑罩；无图回系统底色。
  - `AdaptiveBackgroundText` 修饰器：按行/按区块
    采样——48×48 亮度网格，变换链与背景视图一致
    （fill 裁切+缩放+偏移，模糊以粗网格近似），
    亮度乘罩子衰减后 <0.50 浅字、>0.60 深字、
    中间带保持上一档防滑动闪烁；行中心点随滚动
    移动、onChange 跟随采样。无图回系统默认色。
- `Views/HomeView.swift`：首页 content 与推荐浮窗
  共挂 CustomBackgroundView（同图同效果）；变色
  修饰器挂搜索框、副标题、英雄区、分区标题、
  浮窗区头/占位行，以及 RecommendationCard/Chip、
  SongRow、SearchSongRow、SearchSongColumnRow、
  FavoriteSongRow 六类行/卡片（覆盖首页、搜索三列、
  推荐浮窗、歌单页）。
- `JuheMusicApp.swift`：AppVersion.label v136→v137。
- `Info.plist`：加 NSPhotoLibraryUsageDescription
  （PhotosPicker 本身走系统进程不强制，留作权限
  文案完整性）；ATS 未扩大。

## 档位与假设（明说）
- 文字变色是按行/按区块档，不是安卓的逐字档：
  iOS 无逐字采样通道；一行内跨明暗交界时整行按
  中心点一档。
- 采样坐标以全屏为基准；推荐浮窗不满屏时背景
  铺浮窗、采样仍按全屏坐标近似，交界附近可能
  差一档，罩子默认 0.45 下影响小。
- 导航栏标题、底部迷你卡、标签栏不在变色范围
  （系统材质底，自带可读性）；播放页未挂背景
  （需求口径为首页+推荐浮窗）。
- 界面效果模拟器无用户图验不了，待真机看。

## 离线验证
- 改动文件括号 {}()[] 平衡与基线同级；残留 grep
  无 v136 标签（仅历史注释）。
- 调用签名：PhotosPicker/loadTransferable(iOS16+)、
  Slider Binding 直连 @Published、GeometryReader
  onChange(midY) 均为既有 API 口径；工程无同步组，
  新代码全放既有文件，未新增文件。
- Info.plist 解析通过。

## 真机验收
1. 盖装 v137，设置页标签 v137，探针默认隐藏不变。
2. 设置→背景图选一张图：首页与推荐浮窗同图，
   五滑杆调参即时生效，冷启动还在。
3. 亮图/暗图各一张：文字亮底深字、暗底浅字，
   上下滑动时行文字随脚下明暗切换、不闪烁。
4. 恢复默认背景：回系统底色，文字回默认色。
5. 回归：推荐三按钮、搜索三列、播酷狗收藏歌、
   歌单点开、下载、收藏/取消、歌词。
