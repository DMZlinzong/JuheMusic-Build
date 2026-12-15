# v141 汽水扫码确认步被拒修复

用户 2026-12-15 23:16 真机探针定音（v140）：
`sq-login sdk-glue none → ttwid register code=0 → qr rendered
→ poll status=new → poll status=scanned → poll code=7
backoff=15s`。扫码已通，确认步 code=7 被拒。
基于 ios-v140（731d4dc）新分支 ios-v141，默认分支不动，标签 v141。

## 根因（分级）

- **已实测**：v140 探针 `sdk-glue none`，且扫码后确认步 code=7。
  取码/等待扫码无签名也能过，确认步才查安全签名。
- **已离线验证**：v140 登录 JS 探测的全局名
  （sdkGlue/SdkGlue/__sdk_glue__/bdms.init(错误配置形状)）
  全错，从未调用官方入口 `window._SdkGlueInit(config)`，
  bdms 从未加载、从未钩住 `/passport` 请求，确认请求
  没有 a_bogus 等安全参数；p_zt/p_bd 读的也是猜的全局名，
  恒为 `0`；source_info 形状与实测实现不一致；
  隐藏 WebView 1px，窗口尺寸指纹异常。
- **仍是假设**：补齐初始化后 iOS 真机确认步放行
  （开源实现同口径已在 iOS 实测登录成功，见下）；
  若仍 code=7，探针新行（load/ready/shape）定音卡点；
  2046 官方验证组件 UI 本版仍未做（撞到提示去汽水
  App 验证后重试，同安卓首版口径）。

## 对照出处

只取协议事实、独立重写，未抄代码：

- xTreeRoot/mygo-music-soda（MIT）`login-page.js`：
  动态加载 sdk-glue 1.0.0.36 →
  `window._SdkGlueInit({self:{aid:386088,pageId:24554},
  bdms:{aid:386088,paths:['/passport']}})` →
  等 `window.bdms.init` 就绪且
  `window._SdkGlueLoadingMap.bdms` 清除 →
  source_info → ttwid → 取码/轮询。
  README 记录：纯手工请求扫码后返回 7，改官方 SDK
  网页后 iOS 实测扫码确认登录成功（2026-11-20）。
- 安卓本家 `SODA-PROTOCOL.md` §2.2/§2.5 同口径
  （初始化参数、p_zt/p_bd/request_host/
  account_sdk_source_info、code=7 退避）。

## 施工口径

1. **sdk-glue 初始化链重写**（SodaLoginView.loginJS）：
   动态插入 script 并等 onload（20 秒超时/加载失败
   直接报错停、不取码）→ 校验并调用 `_SdkGlueInit`
   （self aid/pageId + bdms aid/paths=['/passport']）
   → 100ms 步进等 bdms.init 就绪（20 秒超时报错停）
   → source_info → ttwid check/register → get_qrcode
   → 3 秒轮询。轮询/退避保留 v140 口径
   （code=7 退避 15→60 秒、网络 5→30 秒、不重取码）。
2. **确认步参数补全**：p_zt 读 `window.$SECURE_VERSION`、
   p_bd 读 `window._sdkGlueVersionMap.bdmsVersion`
   （每次请求现读，缺省 `0`）；request_host 为
   URL 编码的 origin 再整体编码（与实测实现一致的
   双重编码）；source_info 改实测形状
   （outer 尺寸、notificationPermission、
   request_host=host、request_pathname、
   browser.t 反转时间戳，UTF-8 逐字节 XOR 5 转 hex）；
   fetch 加 15 秒超时与 `redirect:'error'`；
   错误码读取改 data.error_code 优先。
3. **隐藏 WebView 全尺寸垫底**（不可见、不吃触摸），
   窗口尺寸与真机一致，不再 1px；HTML 加 viewport。
4. **探针加细**（sq-login，只记结果/耗时/有无，
   不记 cookie/token/签名值）：
   `sdk-glue load ok ms=N init=0/1` / `load err` /
   `load timeout` / `init err` /
   `sdk-glue ready wait=Nms zt=0/1 bd=0/1` /
   `sdk-glue bdms timeout` /
   首轮 `poll shape csrf=0/1 zt=0/1 bd=0/1 src=0/1 bdms=0/1`。
5. 标签 v141；其余汽水路径（收藏/搜索/推荐/播放/
   下载/歌词）不动。

## 真值表（初始化链）

| 阶段结果 | 动作 |
|---|---|
| 脚本加载失败/20 秒超时 | 报错停，不取码，可重新获取 |
| _SdkGlueInit 缺失/抛错 | 报错停，不取码 |
| bdms.init 20 秒未就绪 | 报错停，不取码 |
| bdms 就绪 | source_info → ttwid → 取码 → 轮询 |
| 轮询 code=7 | 退避 15→60 秒，不重取码 |
| 轮询网络异常 | 退避 5→30 秒，不重取码 |
| 2046/verify | 停，提示先在汽水 App 完成验证 |
| expired/code=2 | 判过期，提示重新获取 |
| confirmed | 收割 cookie 校验落盘（v140 口径） |

## 离线验证

- 登录 JS 抽出 `node --check` 语法通过。
- SodaLoginView.swift 括号 ()/[] 平衡；旧探测残留
  grep 无（sdkNames/sdkInit/猜测版本全局名已删）。
- 标签 v141 唯一来源已改；本机 Linux 无 iOS SDK，
  未做编译验证，构建由父 agent 触发。

## 真机验收（一轮）

盖装 v141：设置页标签 v141；点汽水登录出二维码，
汽水 App 扫码确认后应登录成功显昵称（同机存相册
选图）；全部喜欢含汽水首数；播一首汽水歌、红心
取消再收藏。仍卡住则点版本号唤出探针截 sq-login
链（load/ready/shape/poll 四类行定音）。回归：
三平台搜索/推荐/播放、单曲循环、背景、封面。
