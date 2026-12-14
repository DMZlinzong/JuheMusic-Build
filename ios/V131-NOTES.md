# V131 NOTES —— 酷狗换 App 短信登录

基线：分支 ios-v130（远程 ada09b6）。v130 真机
2026-12-14 20:53 探针定音：gateway fail
code=20017 → refresh fail code=20018，网页收割
token 被 login_by_token 拒（只认 app token）。
用户 2026-12-14 20:55 拍板「换登陆方式」。
本版：手机号+短信验证码（标准版）为主路，
官网页收割降备选小字保留；二维码/密码不做。

## 一、规格出处与常量来源（无一猜值）

全部原样抄 KuGouMusicApi（MakcRe，GitHub 公开仓，
HEAD 795b67b5 时点）：
- util/config.json：appid=1005、clientver=20489、
  srcappid=2919。⚠️ 调研简报写 clientver 11083，
  与源码冲突：11083 只出现在 UA 串
  Android15-1070-11083-46-0-DiscoveryDRADProtocol
  -wifi 里。现续期用 20489 已真机到达服务端回
  20018（签名被接受），全线对齐 20489 不改。
- module/captcha_sent.js：发码 body
  {businessid:5, mobile, plat:3}，原版 baseURL
  http://login.user.kugou.com。
- module/login_cellphone.js：短信登录标准版
  plat=1/support_multi=1/t1=0/t2=0/
  t3="MCwwLDAsMCwwLDAsMCwwLDA="、mobile 脱敏
  （前2+*****+第11位）、key=signParamsKey
  (clienttime_ms)、pk=cryptoRSAEncrypt 大写 hex、
  params=cryptoAesEncrypt({mobile,code})，
  原版 baseURL https://loginserviceretry.kugou.com，
  头 support-calm=1、UA Android16-1070-11440
  -130-0-LOGIN-wifi；回包 secu_params 解密合并。
- module/register_dev.js：⚠️ 路径现行源码为
  /risk/v3/r_register_dev（简报写 v2，以源码
  为准），baseURL https://userservice.kugou.com，
  指纹 dataMap 默认值逐项照抄（Redmi/marble 等），
  playlistAesEncrypt 加密作 body，p=rsaEncrypt2
  ({aes,uid,token})，query part=1/platid=1。
- util/helper.js：signatureAndroidParams
  =MD5(安卓盐+排序k=v拼接+body+安卓盐)，盐
  OIlwieks28dk2k092lksi2UIkp；signParamsKey
  =MD5(appid+盐+clientver+data)。
- util/crypto.js：cryptoAesEncrypt 临时 key 派生
  （md5(tempKey) 前32/后16，AES-CBC/PKCS7 hex）；
  cryptoRSAEncrypt 裸 modPow 左对齐零填充；
  rsaEncrypt2 为标准 PKCS#1 v1.5；playlistAes
  Encrypt 随机6位 key、AES-128 key=md5(key)[0:16]
  iv=md5(key)[16:32]、密文 base64。
- util/request.js：默认参数 dfid/mid/uuid="-"/
  appid/clientver/clienttime，默认头 kg-rc=1、
  kg-thash=5d816a0、kg-rec=1、kg-rf=B9EDA08A
  64250DEFFBCADDEE00F8F25F。

## 二、改动

- KugouClient：设备身份持久化（dfid/mid/guid
  UserDefaults 一次生成永不重掷，优先复用会话
  kugouDfid/kugouMid）；register_dev；发码；
  短信登录；kg-login 探针（只记事件/码、手机号
  脱敏）；续期回 20018 粘性标过期、成功清标记
  并记成功时刻；冷启动 >24h 补刷；aesCBC 泛化
  AES-128/256；RSA 抽 modPow 共用 + PKCS#1 v1.5。
  传输兜底同 v130 真值表：发码 gw-https→
  login-http；登录 retry-https→gw-https→
  login-http；后端答复带码即停、传输错误换程。
  platform 对齐清单进常量区注释：登录/续期/
  register 共用 1005/20489；业务收藏 H5 口径
  （1014/20000）不变（已实证通路不漂移）。
- LoginService：kugouAcceptAppLogin 落盘
  provider=kugouapp、kugouToken 直存、
  accountID=userid、昵称显示；落盘后 force
  续期一次验通路，失败不回滚。
- QRLoginView：酷狗体改短信页（手机号→获取
  验证码 60s 倒计时→验证码→登录），错误码
  20015/20016/20017 分文案（服务端 error_msg
  优先）；官网页备选小字保留。
- SettingsView：标签 v131；kg-login 探针第三行；
  酷狗行「已过期，点此登录」/「重新登录」直达
  短信页，退出保留。
- JuheMusicApp：冷启动补刷挂点（.task）。
- Info.plist ATS 不扩大（新域名均 https；
  login-http 沿用 v130 既有例外）。

## 三、离线验证（已离线验证，未真机实证）

Python/openssl 同算法对拍固定向量：
- signParamsKey(1734000000000)
  =1ea7a4279527c7710aa4df78cecec9b3
- 安卓签名（固定参数+body "QUJD"）
  =d68565ac047af13aefc1ebd4a0917565
- 临时 key a1b2c3d4e5f6g7h8 派生
  key=5c7e0713a19f8e0a428aa1d715f452e3
  iv=428aa1d715f452e3；params AES-256 密文
  openssl 对拍 745870ef…a9ae
- playlist key x7k2p9 派生
  1caa5dc766b21056/4ef4e3a3a1c0a9e3，
  AES-128 密文 base64 openssl 对拍
  eOqM8KKHH9hYK6VbdOiQpEAgZbLwvO7kg9DXyJz4SIE=
- RSA 裸加密 pk 向量 pow() 对拍 a5296a29…；
  PKCS#1 v1.5 块结构 00 02 PS 00 M 定长 128
  核对，p 向量 40c32fd1…
- 脱敏 13812345678→13*****8
- 括号平衡 {}() 全文件平（[] 差 2 为基线既有
  字符串字面量，HEAD 同差）；残留 grep 无
  v130 标签/storeDownloadedFile；调用签名逐个核
  （cookieHeader(from:)、MusicSession 字段、
  SessionStore.session/save、KugouJSON.parse）。

## 四、假设边界（待真机实证）

- 短信发码/登录成功、app token 续期成功均未
  真机实证；交付口径只能说已离线验证。
- register_dev body Content-Type 公开实现未
  明示（axios 字符串默认），我方选 text/plain，
  探针记结局，失败不阻断（dfid="-" 继续）。
- 发码/登录不带旧 token/userid（公开实现 cookie
  透传，我方故意省略防过期 token 干扰）。
- 错误码 20015/20016/20017 文案为码义假设，
  服务端 error_msg 优先显示，真机回包定音。
- 风控（图形验证等）若回码，探针 kg-login
  记码后再定打法；官网页备选仍可退。
