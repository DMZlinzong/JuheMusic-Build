# v148 全部喜欢严格按收藏时间排序

用户 2026-12-16 01:40 定版：几个平台严格按照收藏时间排序；实证刚收藏酷狗歌没排到前面。

## 根因（已离线验证）
- 汽水、咪咕收藏每次同步把 favoriteTime 重打成 now−位次伪时间，概念版无 addtime 条目同理：整列永远是「刚收藏」，压在全部喜欢最前，刚收藏的酷狗歌（真实 collecttime=现在）被埋在汽水/咪咕整列之下。
- 首次见面打戳新戳当轮不参与排序，要等下一轮组装才生效。

## 改动
- SodaClient / MiguClient / KugouLiteClient：删 now−i 伪时间；条目带收藏时间字段取真值（Song.extractFavoriteTime，键链补 collecttime/addtime/add_time），无则 nil。
- MusicSourceAPI.applyFirstSeenStamps 重写（真值表进注释）：有真时间原样；有戳用戳；已建基线平台的新无时间条目戳=now−位次且本轮立即参与；首建基线平台（汽水/咪咕升级首轮）按名次铺进真实时间区间打戳并本轮参与，整列不压顶、相对序保服务端序；基线标记持久化（favorites.firstSeen.baseline.v1），已有戳视为基线已建；fresh 清不在列戳。
- 乐观收藏（RecommendationsService.reconcileFavorites）：新收藏 favoriteTime 一律=now 置顶并落戳（recordOptimisticFavorite），同步刷新不打乱；取消移除+清戳。
- 合并 mergeFavoritesByTime 不变：六平台 favoriteTime 严格降序；第三方分类筛选是同一已排序列表的 filter，序不变。
- 标签 v148。

## 验收
盖装 v148：全部喜欢不再整列汽水/咪咕压顶，按收藏时间交错；App 内收藏一首酷狗歌立即到最前，刷新/冷启动仍在前；取消收藏移除，再收藏回最前；第三方平台筛选内同样时间序；回归六平台同步首数。

## 与安卓对齐（用户 01:41 补充）
- 时间字段取法：Song.extractFavoriteTime 本就是安卓 FavoriteTimeKt 逐项移植（候选键序、秒/毫秒自动判、合法窗口 [2000-01-01, 明天]），v148 键链补酷狗系 collecttime/addtime/add_time。
- 合并：favoriteTime 严格降序同安卓；无时间条目安卓靠平台内名次估时，iOS 在此之上加首次见面打戳持久化（估时只作首建基线），同步不打乱。
- 刚收藏置顶：乐观收藏补 now + 落戳，同安卓收藏即排最前口径。
- 旧注释称汽水 now−i「安卓同口径」是 iOS 压顶根源，与安卓实际按时间排结果不符，v148 已删。
