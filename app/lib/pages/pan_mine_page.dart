import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';

import '../data/net/api.dart';
import 'search_page_v2.dart';
import 'player_page.dart';
import '../data/pan/pan_account.dart';
import '../data/pan/quark_login.dart';
import '../data/pan/quark_client.dart';
import '../data/pan/pan_member_info.dart';
import '../app/app_config.dart';
import '../data/store/history_store.dart';
import '../data/local/catalog_store.dart';
import '../data/local/poster_resolver.dart';
import '../data/local/local_source.dart';
import '../data/store/fav_store.dart';
import '../presentation/common/share_helper.dart';
import '../presentation/common/ui_metrics.dart';
import '../domain/models/history.dart';
import '../infra/trace.dart';
import '../theme/app_theme.dart';
import '../widgets/quark_account_card.dart';
import '../widgets/empty_view.dart';
import 'detail_page.dart';
import 'fav_page.dart';
import 'feedback_page.dart';
import 'history_page.dart';
import 'message_center_page.dart';
import 'offline_page.dart';
import 'settings_page.dart';
import 'theme_center_page.dart';

/// 我的页 —— 底部导航第 3 项（UI_SPEC 第 8 节）
///
/// **本页是全 App 唯一的「黑字」页面**，这点最容易抄错：
/// 首页/搜索/排行都是青蓝底 + 白字，但我的页三块卡片是**半透明白**（实测填充
/// `#869DA7`，即白 34% 叠在壁纸上），黑字压在浅色卡片上才有对比度。
/// 判定依据（`shots/ht3/m1_mine.png` 取色）：`观看历史`/`我的收藏`/`嫁金钗`
/// /`更多`/`主题切换` 的墨迹主色**全部是 `(0,0,0)`**，而首页同位置是 `(255,255,255)`。
///
/// 全部尺寸按 `m1_mine.png`（1080×2340 / dpr 2.75）逐项量测，px ÷ 2.75 = dp：
///
/// ```
/// 头像         x44..230  y148..335   187px → 68dp 圆
/// 登录/注册    x266..478 y192..237   18sp w700 黑
/// 登录后享受…  x266..511 y259..291   13sp 黑，距大字 3dp
/// 💬 / ⚙       x861..913 / x960..1012   y215..266  19dp 线性图标 `#B3DCEF`
/// 卡片1        y382..789  (h=407px=148dp)  x47..1032（左右各 17dp）
/// 卡片2        y822..1053 (h=231px=84dp)
/// 卡片3        y1114..1432(h=319px=116dp)
/// 卡片间距     12dp（1↔2） / 22.1dp（2↔3）
/// ```
///
/// 卡片1 内部（全部相对卡顶 382px 量测，px÷2.75=dp）：
/// ```
/// 卡顶 382 → 标题墨迹顶 440   58px = 21.1dp
/// 标题墨迹 440..476            37px = 13.5dp（14sp w600）
/// 标题墨迹底 476 → 封面顶 525  49px = 17.8dp
/// 封面 525..684               159px = 57.8dp
/// 封面底 684 → 片名墨迹顶 698  14px =  5.1dp
/// 片名墨迹 698..728            31px = 11.3dp（12sp，片名左 / 集数右，单行）
/// 片名墨迹底 728 → 卡底 788    60px = 21.8dp
/// ```
/// 横滑封面 112×58.2dp、清单左内边距 16dp、间距 10.2dp，
/// 第 3 张封面被卡片右缘裁掉 ~13%，所以横滑列表**不能有右内边距**。

/// ── 以下色值全部真机逐像素实测（`shots/ht3/_m1.png`，河豚「默认主题」白皮）──
///
/// | 元素 | 实测 |
/// |---|---|
/// | 页面底 | `#F5F5F5`（y=1500 全行 `(245,245,245)`） |
/// | 卡片底 | `#FFFFFF`（y=700 卡内 `(255,255,255)`） |
/// | 卡片阴影 | 卡外 2~3px `#E5E5E5`，扩散 ~12px（y=789/790 = `(229,229,229)`） |
/// | 卡片左边距 | 46px = 16.7dp（x=47 起白，页宽 1080） |
/// | hero 渐变 | **二维网格渐变**（非单轴）：y=0 行 `#BDD8F1`蓝→`#F6CEC2`粉→`#ECEEF1`灰；y=660 行 `#FDB896`橙→`#D8CAC9`→`#C2D4E7`蓝灰 |
/// | hero 高度 | 屏幕 y=0（状态栏后面）→ y=660px **硬切**成页底 `#F4F4F4` = 240dp |
/// | 四宫格图标 | `#FF1C1C` 红（2867 个红像素，主峰 `(255,33,33)`） |
/// | 顶部消息/齿轮 | `#666666` |
/// | 卡片标题「观看历史」「更多」 | `#666666` 14sp w600 |
/// | 片名 / 集数 / 登录/注册 | `#333333` |
/// | 次要文字「登录后享受更多」 | `#666666` |
///
/// 暗皮（青）保留旧实测：半透明白卡 `#869DA7`、深青图标 `#3E6D82`、
/// 淡蓝顶部图标 `#B3DCEF`、黑字压在浅色卡上。
///
/// 卡片底：白皮纯白实色；暗皮仍是「白 34% 叠壁纸」，换壁纸跟着变（和河豚同逻辑）。
Color get _cardFill =>
    AppTheme.spec.isDark ? const Color(0x57FFFFFF) : AppTheme.card;

/// 卡片投影：白皮实测卡外最深 `#E5E5E5`（页底 `#F5F5F5`，差 6.5%），扩散 ~12px。
/// 暗皮不加（旧版就没有，壁纸上一圈黑影会脏）。
const List<BoxShadow> _kCardShadow = [
  // 实测：卡顶上方 y380..381 与卡底下方 y790..791 都是稳定 `(229,229,229)`
  // （页底 244 → 压暗 6%），向外 ~10px 回到页底，上下基本对称 → offset 只留 1。
  BoxShadow(color: Color(0x14000000), blurRadius: 10, offset: Offset(0, 1)),
];

/// 卡片圆角：实测圆角拟合 r≈36px = 13dp
const double _kCardRadius = 13;

// ── 沃TV「我的」页几何常量（2026-12-07 08:35 真机实测，px ÷ 3 = dp）──────────
//
// 账号卡：x 22..384.3（左右各 22）、y 117.3..298.0（高 180.7）
// 卡内三段（绝对 y）：有效期 194.3 / 网盘空间 233.3 / 进度条 257.3 / 已用·剩余 269.3
// 分隔线 222.7（#E1E4E8，1dp）、进度条轨 #CED3D8、4dp 高
// 收藏标题 21,316（行 303.3..351.3）、数量 61,319.3、搜索 44 | 编辑 50 | → 44 首尾相接，右缘 397.7
// 收藏/观看卡：x 21 起、宽 233.3、海报 16:9 = 131.3、卡片间距 13
const double _kCardPadH = 22; // 账号卡左右边距
const double _kTopbarToCard = 9; // 顶栏底 108.3 → 卡顶 117.3
const double _kEdgeL = 21; // 标题行 / 卡片列表左边距
const double _kEdgeR = 9; // 右侧按钮距屏右（406.7-397.7）
const double _kHeaderH = 48; // 标题行高（303.3..351.3）
const double _kCardToHeader = 5.3; // 卡底 298.0 → 收藏标题行 303.3
const double _kFavToNextHeader = 5.1; // 收藏区底 511.6 → 观看记录标题行 516.7
const double _kSecTitleSp = 8; // 标题尾 → 数量（53 → 61）
const double _kCardW = 233.3; // 收藏 / 观看卡宽
const double _kPosterH = 131.3; // 海报高（233.3 ÷ 16:9 = 131.2）
const double _kCardGapX = 13; // 卡片横向间距（267.3-21-233.3）
const double _kFavBlockH = 160.3; // 收藏卡总高：海报 131.3 + 3.3 + 片名 25.7
const double _kHistBlockH = 180.3; // 观看卡总高：海报 131.3 + 片名 + 集数行

/// hero 高度：实测渐变从屏幕 y=0 一直铺到 y=660px 处**硬切**成页底 `#F4F4F4`
/// （x=20 竖扫：y=655 `(253,184,150)` → y=660 `(244,244,244)`，中间没有任何过渡）。
/// 660px ÷ 2.75 = 240dp，从屏幕顶算起，包含状态栏那一段。
const double _kHeroH = 240;

/// 四宫格线性图标：白皮 `#FF1C1C` 红（实测），暗皮 `#3E6D82` 深青
Color get _lineIcon =>
    AppTheme.spec.isDark ? const Color(0xFF3E6D82) : AppTheme.accent;

/// 顶部两个线性图标（消息气泡 / 齿轮）：白皮 `#666666`，暗皮 `#B3DCEF`
Color get _topIcon =>
    AppTheme.spec.isDark ? const Color(0xFFB3DCEF) : AppTheme.textSub;

/// 主文字：白皮 `#333333`，暗皮黑
Color get _ink => AppTheme.spec.isDark ? Colors.black : AppTheme.textMain;

/// 卡片标题 / 次要文字：白皮 `#666666`，暗皮黑
Color get _inkSub => AppTheme.spec.isDark ? Colors.black : AppTheme.textSub;

/// 封面占位 / 加载中底色：白皮用 `#F1F1F1`（chipGlass），暗皮沿用白色 20%
Color get _placeholderFill =>
    AppTheme.spec.isDark ? const Color(0x33FFFFFF) : AppTheme.chipGlass;

/// 我的页：头像 + 观看历史横滑卡 + 四宫格 + 更多
class PanMinePage extends StatelessWidget {
  const PanMinePage({super.key});

  @override
  Widget build(BuildContext context) {
    final dark = AppTheme.spec.isDark;
    // 状态栏高度：hero 要从屏幕 y=0 起画（河豚截图 y=0 就已经是渐变）。
    // 根壳把内容放进了 SafeArea，MediaQuery 的 padding 与 viewPadding 都被扣成 0，
    // 只能直接读平台视图的物理 padding（见 core/ui_metrics.dart 的注释），
    // 再把这个高度当成负偏移顶到安全区外面去。
    final topPad = statusBarHeight(context);
    return Scaffold(
      // 白皮：页面底 #F5F5F5（实测），纯白只给卡片；
      // 暗皮：透明，透出底栏壳铺的壁纸 + 半透明卡片
      backgroundColor: dark ? Colors.transparent : AppTheme.surface,
      body: ListView(
        padding: EdgeInsets.zero,
        children: <Widget>[
          // 2026-12-05 龙哥：「把背景也换掉」—— 原来顶部压了一块 660px 高的
          // 橙蓝渐变 hero（沿河豚截图的色带），跟沃TV 的纯白页差得很远。
          // 现在 hero 整个去掉，页底就是 #F5F5F5，卡片纯白，和沃TV 一致。
          const SizedBox(height: 4),
          const _MineTopBar(),
          const _AccountCard(),
          // 2026-12-07 U1：标题行按沃TV 实测重排（21 左边距 + 数量 + 44/50/44 三个按钮）
          const SizedBox(height: _kCardToHeader),
          _secTitle(
            context,
            '收藏',
            count: ValueListenableBuilder<int>(
              valueListenable: FavStore.revision,
              builder: (_, _, _) => Text(
                '${FavStore.cached.length}',
                style:
                    TextStyle(fontSize: 11.5, height: 16 / 11.5, color: _inkSub),
              ),
            ),
            onSearch: () => _push(context, const SearchPageV2()),
            onEdit: () => _push(context, const FavPage()),
            onAll: () => _push(context, const FavPage()),
          ),
          const _FavRow(),
          const SizedBox(height: _kFavToNextHeader),
          _secTitle(
            context,
            '观看记录',
            count: ValueListenableBuilder<int>(
              valueListenable: HistoryStore.revision,
              builder: (_, _, _) => Text(
                '${HistoryStore.aggregated().length}',
                style:
                    TextStyle(fontSize: 11.5, height: 16 / 11.5, color: _inkSub),
              ),
            ),
            onEdit: () => _confirmClearHistory(context),
            onAll: () => _push(context, const HistoryPage()),
          ),
          const _WatchHistoryCard(),
          const SizedBox(height: 28),
        ],
      ),
    );
  }
}

/// 卡片封面（2026-12-07 海报修复）：拿不到 URL 时**异步回填**，不再是死灰块。
///
/// 现场：`我的`页观看记录里有几部片是网盘/搜索来源，`HistoryItem.cover` 是空串，
/// 内置目录又只有同名同片才补 —— 这几张卡永远灰着。
/// 现在交给 [PosterResolver] 三级回退（目录 → D3 搜索索引 → 豆瓣），
/// 解析到就 setState 换图，并落进 `poster_v1` 缓存，下次免解析。
class _CoverImage extends StatefulWidget {
  const _CoverImage({
    required this.title,
    required this.known,
    this.radius = 6,
  });

  final String title;

  /// 调用方已有的封面（非空就直接用，不发任何请求）。
  final String known;
  final double radius;

  @override
  State<_CoverImage> createState() => _CoverImageState();
}

class _CoverImageState extends State<_CoverImage> {
  String _url = '';
  bool _retried = false;

  @override
  void initState() {
    super.initState();
    _url = widget.known.trim();
    if (_url.isEmpty) _kick();
  }

  @override
  void didUpdateWidget(covariant _CoverImage old) {
    super.didUpdateWidget(old);
    if (widget.known.trim() != old.known.trim() ||
        widget.title.trim() != old.title.trim()) {
      _url = widget.known.trim();
      _retried = false;
      if (_url.isEmpty) _kick();
    }
  }

  void _kick() {
    final cached = PosterResolver.instance.peek(widget.title);
    if (cached.isNotEmpty) {
      setState(() => _url = cached);
      return;
    }
    unawaited(PosterResolver.instance
        .resolve(widget.title, known: widget.known)
        .then((u) {
      if (!mounted || u.isEmpty) return;
      setState(() => _url = u);
    }));
  }

  /// 2026-12-07（死链）：图片**真的加载失败**了才走这里。
  ///
  /// 没有 `x-expires` 的链接（`githublife.com`、`xinlangtupian.com` 这类）
  /// 静态判断不出死活，只有 404 才知道。规则：**每条标题最多重解析一次**，
  /// 清掉解析缓存 → 重新走四级回退 → 换到新 URL 就回写到历史记录。
  void _onLoadError(String failedUrl) {
    if (_retried || !mounted) return;
    final raw = _url; // 记录里存的是**原始** URL（没加 Api.img 前缀），比对和回写都用它
    if (raw.isEmpty) return;
    _retried = true;
    unawaited(() async {
      unawaited(CachedNetworkImage.evictFromCache(failedUrl));
      await PosterResolver.instance.invalidate(widget.title);
      final fresh = await PosterResolver.instance
          .resolve(widget.title, force: true);
      if (!mounted) return;
      if (fresh.isEmpty || fresh == raw) {
        trace('poster.dead.giveup', 't="${widget.title}"');
        return;
      }
      unawaited(HistoryStore.replaceCover(widget.title, raw, fresh));
      trace('poster.dead.fixed', 't="${widget.title}"');
      if (mounted) setState(() => _url = fresh);
    }());
  }

  @override
  Widget build(BuildContext context) {
    final t = widget.title.trim();
    final ch = t.isEmpty ? '影' : String.fromCharCode(t.runes.first);
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.radius),
      child: _url.isEmpty
          // 2026-12-07：解析不到封面时不再画一块死灰 —— 用「渐变底 + 片名首字」当占位，
          // 观感上仍是一张卡，而不是缺口（测试用的假片名 `tool` 这类永远没海报）。
          ? Container(
              decoration: const BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [Color(0xFF4A5568), Color(0xFF2D3748)],
                ),
              ),
              alignment: Alignment.center,
              child: Text(
                ch,
                style: TextStyle(
                  fontSize: widget.radius >= 8 ? 30 : 22,
                  fontWeight: FontWeight.w700,
                  color: Colors.white.withOpacity(0.85),
                ),
              ),
            )
          : CachedNetworkImage(
              imageUrl: Api.img(_url),
              fit: BoxFit.cover,
              placeholder: (_, _) => ColoredBox(color: _placeholderFill),
              // 2026-12-07（死链）：加载失败 = 这个 URL 真的废了。
              // 立刻安排一次重解析（每卡一次），换到就回写记录，换不到就留占位。
              errorWidget: (_, url, _) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  _onLoadError(url);
                });
                return ColoredBox(color: _placeholderFill);
              },
            ),
    );
  }
}

/// ── hero 网格色表（30 行 × 9 列，从 `shots/ht3/_m1.png` 反采样）──
///
/// 生成器：`shots/ht3/_gen_hero_grid.py`（可重跑）。采样规则：
/// y ≤ 378 用 30×3 窗口中值（抗状态栏图标 / 头像高光 / 文字边缘）；
/// y ≥ 380 卡片完全遮挡，只取 x∈[2,44]∪[1036,1078] 的左右页边带均值再行内插值；
/// 被遮挡格按逐列纵向线性插值补齐（二维扩散会横向渗色，实测会脏）。
/// x/y 都是相对 hero 盒子的归一化比例，px ÷ 1080 / 660 得来。
const List<double> _kHeroXs = <double>[
  0.02778, 0.13889, 0.25000, 0.36111, 0.47222,
  0.58333, 0.69444, 0.80556, 0.97222,
];

const List<double> _kHeroYs = <double>[
  0.00000, 0.03030, 0.06061, 0.09091, 0.12121,
  0.15152, 0.18182, 0.21212, 0.24242, 0.27273,
  0.30303, 0.33333, 0.36364, 0.39394, 0.42424,
  0.45455, 0.48485, 0.51515, 0.54545,
  0.60606, 0.63636, 0.66667, 0.71212, 0.75758,
  0.81818, 0.87879, 0.93939, 0.99242, 0.99848,
];

// 行 = 上表 y 采样点（0/20/40/…/380/400/420/440/470/500/540/580/620/655/659 px）
const List<List<int>> _kHeroGrid = <List<int>>[
  [0xBDD8F1, 0xC2DAF2, 0xEEE3E3, 0xF7DAD1, 0xF6CEC2, 0xF4CEC6, 0xF7DED6, 0xF5EAE9, 0xECEEF1], // y=0
  [0xBCD8F1, 0xC1D9F2, 0xE6DFE3, 0xF2D7D0, 0xF4CCC2, 0xF2CDC5, 0xF5DCD5, 0xF5EAE9, 0xECEEF1], // y=20
  [0xBCD7F1, 0xC0D8F1, 0xDDDBE3, 0xEED4CE, 0xF2CAC2, 0xF1CCC4, 0xF3DAD4, 0xF5EAE9, 0xEDEEF1], // y=40
  [0xBCD6F0, 0xBED7F0, 0xD4D7E3, 0xEAD0CC, 0xF0C8C2, 0xF0CBC3, 0xF2D8D3, 0xF5EAE9, 0xEEEEF2], // y=60
  [0xBBD6F0, 0xBDD6F0, 0xCCD3E3, 0xE5CDCB, 0xEDC7C1, 0xEECAC2, 0xF0D7D2, 0xF5E9E9, 0xEEEFF2], // y=80
  [0xBAD6F0, 0xBCD6F0, 0xC4D0E2, 0xE0CACA, 0xEAC6C0, 0xECC8C2, 0xEED6D2, 0xF4E8E8, 0xEEF0F2], // y=100
  [0xBAD5EF, 0xBAD5EF, 0xBBCCE2, 0xDCC6C8, 0xE8C4C0, 0xEBC7C1, 0xEDD4D1, 0xF4E8E8, 0xEFF0F3], // y=120
  [0xB9D4EE, 0xBDD5ED, 0xB8CEE5, 0xD5C7CD, 0xE5C4C2, 0xEBC7C2, 0xEBD0CD, 0xF1E7E6, 0xEFF0F3], // y=140
  [0xB9D4EE, 0xC0D5EB, 0xB8D0E9, 0xCDC8D3, 0xE3C5C4, 0xE7C7C3, 0xE9D0CD, 0xECE3E2, 0xEFF0F3], // y=160
  [0xB8D3ED, 0xC3D5E9, 0xB8D2EB, 0xC6CAD9, 0xDEC5C6, 0xE7C7C3, 0xE7CDCA, 0xEADFE0, 0xEFF0F3], // y=180
  [0xB7D3EC, 0xC6D5E7, 0xBCD3EA, 0xCBCDDA, 0xE1CBCA, 0xE5C7C3, 0xE7CDCA, 0xE8DBDC, 0xEFF0F3], // y=200
  [0xB5D2EC, 0xC9D5E4, 0xC0D4E9, 0xD0D0DB, 0xE4D1CE, 0xE3C6C4, 0xE7CDCA, 0xE6DADB, 0xEEF0F3], // y=220
  [0xB5D2EC, 0xCCD5E2, 0xC4D5E8, 0xD4D3DC, 0xE7D7D2, 0xE1C8C7, 0xE3CBC9, 0xE5D9DA, 0xECEEF1], // y=240
  [0xB5D2EC, 0xCFD6E0, 0xC8D6E7, 0xD8D6DD, 0xEADDD6, 0xE0C8C7, 0xE3CBC9, 0xE4D8D8, 0xECEEF1], // y=260
  [0xB5D2EC, 0xD2D6DD, 0xCBD7E6, 0xDDDADE, 0xEEE3DA, 0xDFCACB, 0xE3CBC9, 0xE2D6D7, 0xE9EAEF], // y=280
  [0xB5D2EC, 0xD5D6DA, 0xCED8E6, 0xE2DEDE, 0xF2E8DE, 0xDDCCCE, 0xE0CBCB, 0xE1D4D5, 0xE5E7ED], // y=300
  [0xB7D2EC, 0xD8D7D8, 0xD2DAE5, 0xE6E1DF, 0xF5EEE1, 0xDED1D3, 0xDFCCCC, 0xDFD3D4, 0xE1E4EC], // y=320
  [0xBED5EA, 0xDBD8D6, 0xE2DDDA, 0xF1E6D1, 0xF8EEDA, 0xE1D8D7, 0xDDCCCE, 0xDED2D4, 0xDDE2EB], // y=340
  [0xCCD6E2, 0xDED8D3, 0xEEDFC7, 0xF8E4C7, 0xFBEED1, 0xE3DEDA, 0xDDCDD0, 0xDED2D5, 0xDBE0EA], // y=360
  [0xEBD3BF, 0xE9D4C4, 0xE6D6CA, 0xE4D8CF, 0xE2D9D4, 0xE0DAD9, 0xDEDCDE, 0xDBDEE4, 0xD9DFE9], // y=400
  [0xF6CFAC, 0xF2D1B4, 0xEED2BB, 0xEAD4C2, 0xE6D6CA, 0xE2D8D2, 0xDEDAD9, 0xDADBE0, 0xD6DDE8], // y=420
  [0xFCC8A1, 0xF7CAAA, 0xF2CDB2, 0xEDD0BB, 0xE8D2C4, 0xE3D4CD, 0xDED7D6, 0xD9DADE, 0xD4DCE7], // y=440
  [0xFDC399, 0xF8C6A3, 0xF2C9AC, 0xEDCCB6, 0xE8CFC0, 0xE2D2CA, 0xDDD5D4, 0xD7D8DD, 0xD2DBE7], // y=470
  [0xFDC097, 0xF8C3A1, 0xF2C7AB, 0xECCAB5, 0xE7CEBF, 0xE2D1C9, 0xDCD4D3, 0xD6D8DD, 0xD1DBE7], // y=500
  [0xFDBC97, 0xF7C0A1, 0xF1C3AB, 0xEBC7B5, 0xE5CABF, 0xDFCEC9, 0xD9D2D3, 0xD3D5DD, 0xCDD9E7], // y=540
  [0xFDBA96, 0xF6BDA0, 0xEFC0AA, 0xE8C4B4, 0xE0C7BE, 0xD9CAC7, 0xD2CED1, 0xCBD1DB, 0xC4D4E5], // y=580
  [0xFDB896, 0xF6BBA0, 0xEEBFAA, 0xE6C2B4, 0xDFC6BE, 0xD8C9C8, 0xD0CCD2, 0xC8D0DC, 0xC1D3E6], // y=620
  [0xFDB896, 0xF6BCA0, 0xEEBFAA, 0xE7C2B4, 0xE0C6BE, 0xD8CAC9, 0xD1CDD3, 0xC9D0DD, 0xC2D4E7], // y=655
  [0xFDB896, 0xF6BCA0, 0xEEBFAA, 0xE7C2B4, 0xE0C6BE, 0xD8CAC9, 0xD1CDD3, 0xC9D0DD, 0xC2D4E7], // y=659
];

/// 顶部淡彩 hero：河豚白皮实测是**二维网格渐变**，不是单轴线性——
/// 左上角偏蓝 `#BDD8F1`、中上偏粉 `#F6CEC2`、右上灰 `#ECEEF1`，
/// 到 y=380 附近整体转灰，y≥400 左橙 `#FDB896` / 右蓝灰 `#C2D4E7`，
/// 到 y=660px 直接**硬切**成页底 `#F4F4F4`（没有任何淡出过渡）。
class _HeroGradient extends StatelessWidget {
  const _HeroGradient();

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      // 网格要逐帧重绘代价不高，但它是静态图，包一层把结果缓存成位图
      child: RepaintBoundary(
        child: CustomPaint(
          painter: _HeroPainter(),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }
}

/// 用三角形网格 + 顶点色（Gouraud 插值）铺出 30×9 的色场。
///
/// 为什么不用 `LinearGradient`：河豚这张 hero 是二维的（横向蓝→粉→灰、
/// 纵向再由灰转橙），任何单轴渐变都拼不出来；为什么不用逐格 `drawRect`
/// + 渐变：格子之间会出现 20px 宽的色阶断层（y=380→440 那段每行差 10~15/255）。
/// 三角网格对相邻行做线性插值，过渡是连续的。
class _HeroPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // 采样点只覆盖 30..1050px（左右各留 30px 边距是为了避开圆角/裁切），
    // 但背景必须铺满整宽 —— 左右各补一列，颜色沿用最外侧采样列，
    // 否则 x<30 / x>1050 会漏出页底，真机实测边缘出现两条白边。
    final xs = <double>[0, for (final t in _kHeroXs) t * w, w];
    final cols = xs.length;
    final rows = _kHeroYs.length;

    final positions = <Offset>[];
    final colors = <Color>[];
    for (var r = 0; r < rows; r++) {
      // 最后一行的采样点是 659/660，留 0.4dp 空隙；直接贴到底边避免漏白
      final y = (r == rows - 1) ? h : _kHeroYs[r] * h;
      for (var c = 0; c < cols; c++) {
        final src = c == 0
            ? 0
            : (c == cols - 1 ? _kHeroXs.length - 1 : c - 1);
        positions.add(Offset(xs[c], y));
        colors.add(Color(0xFF000000 | _kHeroGrid[r][src]));
      }
    }

    // 每个格子拆两个三角形，对角线方向统一（左上→右下），避免交错出锯齿
    final indices = <int>[];
    for (var r = 0; r < rows - 1; r++) {
      for (var c = 0; c < cols - 1; c++) {
        final tl = r * cols + c;
        final tr = tl + 1;
        final bl = tl + cols;
        final br = bl + 1;
        indices.addAll(<int>[tl, tr, bl, tr, br, bl]);
      }
    }

    final vertices = ui.Vertices(
      ui.VertexMode.triangles,
      positions,
      colors: colors,
      indices: indices,
    );
    // 顶点色本身不透明，srcOver 叠在默认画笔上结果就是顶点色
    canvas.drawVertices(vertices, BlendMode.srcOver, Paint());
  }

  @override
  bool shouldRepaint(covariant _HeroPainter oldDelegate) => false;
}

// ───────────────────────────── 顶部用户区 ─────────────────────────────

/// 沃TV 同款「收藏」区（2026-12-05 1:1 复刻）：16:9 宽幅大卡横滑，
/// 片名压在封面左下。
///
/// 数据直接用现成的 `FavStore`（详情页那颗星就在写它，只是以前「我的」页没读）。
class _FavRow extends StatefulWidget {
  const _FavRow();

  @override
  State<_FavRow> createState() => _FavRowState();
}

class _FavRowState extends State<_FavRow> {
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await FavStore.load();
    if (mounted) setState(() => _loading = false);
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: FavStore.revision,
      builder: (context, _, _) {
        final items = FavStore.cached.take(20).toList();
        if (_loading || items.isEmpty) {
          // 2026-12-09：原来这里是一行纯灰字 `Text('还没有收藏的剧')`，
          // 是全 App 空态统一后唯一漏掉的一处（真机实测「我的页收藏 0」纯灰字）。
          // 文案原样交给 EmptyView（不改字），只换观感：图标 + 居中。
          // 默认白皮下 EmptyView 的主文案色 `AppTheme.textSub` 与本页原来的
          // `_inkSub` 是同一个值（#666666），字色零变化；块高沿用 _kFavBlockH，
          // 不引起下方「观看记录」标题行位移。
          return const SizedBox(
            height: _kFavBlockH,
            child: EmptyView(text: '还没有收藏的剧', icon: Icons.star_border),
          );
        }
        // 2026-12-07 U1：沃TV 实测 —— 卡宽 233.3、海报 16:9 = 233.3×131.3、
        // 卡间距 13、左边距 21，**片名在海报下方**（原来压在海报左下、卡占满整宽）。
        return SizedBox(
          height: _kFavBlockH,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(left: _kEdgeL),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(width: _kCardGapX),
            itemBuilder: (_, i) {
              final it = items[i];
              return SizedBox(
                width: _kCardW,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    GestureDetector(
                      onTap: () => _push(
                        context,
                        DetailPage(id: it.id, name: it.name, cover: it.cover),
                      ),
                      child: ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          width: _kCardW,
                          height: _kPosterH,
                          child: _CoverImage(
                              title: it.name, known: it.cover, radius: 6),
                        ),
                      ),
                    ),
                    const SizedBox(height: 3.3),
                    Text(
                      it.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        height: 26 / 17,
                        fontWeight: FontWeight.w600,
                        color: _ink,
                      ),
                    ),
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }
}

/// 类型标签（2026-12-06 龙哥）：短剧 / 剧集 / 电影 / 动漫 / 综艺。
///
/// 数据优先级：
/// 1. `catalog_meta` 的 `c`：漫剧 → 动漫；真人剧 / AI剧 → 短剧（红果是短剧平台）；
/// 2. 取不到再看片名关键词（夸克来的电影/综艺/番剧）；
/// 3. 都没有 → 剧集。
String _typeLabel(int id, String name) {
  final String c = LocalSource.typeOf('$id');
  if (c == '漫剧') return '动漫';
  if (c == '真人剧' || c == 'AI剧') return '短剧';
  if (name.contains('电影')) return '电影';
  if (name.contains('综艺')) return '综艺';
  if (name.contains('动漫') ||
      name.contains('动画') ||
      name.contains('番剧') ||
      name.contains('年番')) {
    return '动漫';
  }
  return '剧集';
}

/// 小标签样式：灰底 + 9.5sp 字，压在剧名前面。
Widget _typeTag(String label, {bool onImage = false}) {
  return Container(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
    margin: const EdgeInsets.only(right: 4),
    decoration: BoxDecoration(
      color: onImage ? const Color(0x66000000) : _inkSub.withOpacity(0.12),
      borderRadius: BorderRadius.circular(3),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 9.5,
        height: 1.1,
        color: onImage ? Colors.white : _inkSub,
      ),
    ),
  );
}

/// 区块标题行（沃TV 1:1，2026-12-07 08:35 实测）
///
/// 左「标题 + 数量」，右侧三个按钮首尾相接：搜索 44×44 / 编辑 50×48 / → 44×44，
/// 右缘 397.7（屏宽 406.7 − 9）。行高 48（303.3..351.3），标题墨迹 316..339。
Widget _secTitle(BuildContext context, String title,
    {Widget? count,
    VoidCallback? onSearch,
    VoidCallback? onEdit,
    VoidCallback? onAll}) {
  return SizedBox(
    height: _kHeaderH,
    child: Row(
      children: [
        const SizedBox(width: _kEdgeL),
        Text(title,
            style: TextStyle(
                // 沃TV 标题墨迹 14.7dp 高 / 2 字 30 宽 ⇒ 15.5sp（原来 17 ⇒ 墨迹 16.3）
                fontSize: 15.5,
                height: 23 / 15.5,
                fontWeight: FontWeight.w700,
                color: _ink)),
        if (count != null) ...[
          const SizedBox(width: _kSecTitleSp),
          count,
        ],
        const Spacer(),
        // 沃TV 收藏行右侧是 🔍 + 编辑 + →，观看记录行是 编辑 + →
        if (onSearch != null) _hdrBtn(Icons.search, '搜索收藏', onSearch),
        if (onEdit != null)
          SizedBox(
            width: 50,
            height: _kHeaderH,
            child: InkResponse(
              onTap: onEdit,
              radius: 24,
              child: Center(
                child:
                    Text('编辑', style: TextStyle(fontSize: 13, color: _inkSub)),
              ),
            ),
          ),
        if (onAll != null) _hdrBtn(Icons.arrow_forward, '全部', onAll),
        const SizedBox(width: _kEdgeR),
      ],
    ),
  );
}

/// 标题行右侧的图标按钮：固定 44×44 命中区 + 语义标签（供 uiautomator 取 bounds）
Widget _hdrBtn(IconData icon, String label, VoidCallback onTap) {
  return Semantics(
    label: label,
    button: true,
    child: SizedBox(
      width: 44,
      height: 44,
      child: InkResponse(
        onTap: onTap,
        radius: 22,
        child: Icon(icon, size: 20, color: _inkSub),
      ),
    ),
  );
}

/// 清空观看记录（沃TV 标题行的「编辑」在那边是多选，我们给一次性清空）。
Future<void> _confirmClearHistory(BuildContext context) async {
  final ok = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      content: const Text('清空全部观看记录？'),
      actions: [
        TextButton(
            onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
        TextButton(
            onPressed: () => Navigator.pop(c, true), child: const Text('清空')),
      ],
    ),
  );
  if (ok == true) await HistoryStore.clear();
}

/// 沃TV 同款顶栏（2026-12-05 1:1 复刻）：
/// 左返回箭头 · 中间昵称 · 右齿轮设置。
class _MineTopBar extends StatefulWidget {
  const _MineTopBar();

  @override
  State<_MineTopBar> createState() => _MineTopBarState();
}

class _MineTopBarState extends State<_MineTopBar> {
  String _nick = '';

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) return;
    final info = await QuarkQrLogin.accountOf(cookie);
    if (!mounted) return;
    setState(() => _nick = info?.nickname ?? '');
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      // 2026-12-07 U1：下边距 6→9，整行 63dp（45.3..108.3），图标中心 75.3
      // ——沃TV 实测图标中心 74.8（返回 23.3..38.3 / 齿轮 366.7..384.3，y 66.7..82.7）
      padding: const EdgeInsets.fromLTRB(6, 6, 6, 9),
      child: Row(
        children: [
          IconButton(
            // 沃TV 返回箭头墨迹 15.3×13dp：`arrow_back_ios_new`@18 只有 8.7 宽，换整箭头
            icon: const Icon(Icons.arrow_back, size: 22),
            color: _ink,
            onPressed: () {
              final nav = Navigator.of(context);
              if (nav.canPop()) nav.pop();
            },
          ),
          Expanded(
            child: Text(
              _nick.isEmpty ? '我的' : _nick,
              textAlign: TextAlign.center,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                // 沃TV 昵称墨迹 54dp / 4 字 = 13.5dp 一字 ⇒ 13.5sp（原来 16.5，墨迹宽 82.3）
                fontSize: 13.5,
                height: 16 / 13.5,
                fontWeight: FontWeight.w600,
                color: _ink,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.settings_outlined, size: 20),
            color: _ink,
            onPressed: () => _push(context, const SettingsPage()),
          ),
        ],
      ),
    );
  }
}

/// 沃TV 同款「账号卡」（2026-12-05 1:1 复刻）。
///
/// 结构：SVIP 角标叠头像左上 + 头像圆 + 「夸克账号」/「夸克网盘已连接」+ 云图标。
///
/// 沃TV 那张卡下面还有「有效期至 xxx」和「网盘空间 5% + 进度条 + 已用/剩余」，
/// 那两块需要夸克的会员信息 / 容量接口 —— 我们目前只有 cookie 和昵称，
/// 没有这两个数。**不画假的**，等接口接上再补。
class _AccountCard extends StatefulWidget {
  const _AccountCard();

  @override
  State<_AccountCard> createState() => _AccountCardState();
}

class _AccountCardState extends State<_AccountCard> {
  QuarkAccountInfo? _info;
  PanMemberInfo? _member;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    // 昵称和容量并行拿：容量走 `/1/clouddrive/member`，失败了不影响昵称上屏
    final infoF = QuarkQrLogin.accountOf(cookie);
    final memberF = QuarkClient(cookie).memberInfo();
    final info = await infoF;
    final member = await memberF;
    if (!mounted) return;
    setState(() {
      _info = info;
      _member = member;
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final m = _member;
    final logged = info != null && info.nickname.isNotEmpty;
    return Container(
      // 2026-12-07 U1：左右各 22（沃TV 卡 x 22..384.3）、顶 117.3 起、高 180.7
      margin:
          const EdgeInsets.fromLTRB(_kCardPadH, _kTopbarToCard, _kCardPadH, 0),
      padding: const EdgeInsets.fromLTRB(17, 13, 17, 13),
      decoration: BoxDecoration(
        color: _cardFill,
        borderRadius: BorderRadius.circular(_kCardRadius),
        boxShadow: _kCardShadow,
      ),
      child: InkWell(
        onTap: _tapAccount,
        borderRadius: BorderRadius.circular(_kCardRadius),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              height: 53.5,
              child: Row(
                children: [
                  // 头像：沃TV 是 52dp 圆（无白描边），SVIP 药丸压在圆的右上角
                  // 实测：圆 x 39..91 / y 130.7..183、药丸 x 53.7..91 / y 131.0..153.0
                  SizedBox(
                    width: 52,
                    height: 52,
                    child: Stack(
                      clipBehavior: Clip.none,
                      children: [
                        Positioned(
                          left: 0,
                          top: 0,
                          child: ClipOval(
                            child: SizedBox(
                              width: 52,
                              height: 52,
                              child: _loading
                                  ? const ColoredBox(color: Color(0xFFEDEEF0))
                                  : _Avatar(
                                      size: 52, avatar: info?.avatar ?? ''),
                            ),
                          ),
                        ),
                        if (logged)
                          Positioned(
                            right: -0.7,
                            top: 0.6,
                            child: _VipBadge(
                              text: (info.member
                                          .toUpperCase()
                                          .contains('SUPER') ||
                                      info.member.toUpperCase().contains('SVIP'))
                                  ? 'SVIP'
                                  : 'VIP',
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 15),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        // 沃TV「夸克账号」墨迹 21.7dp 高 / 4 字 89.7 宽 ⇒ 22.5sp（原来 16.5）
                        const SizedBox(height: 2.75),
                        SizedBox(
                          height: 27,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              '夸克账号',
                              style: TextStyle(
                                fontSize: 22.5,
                                height: 27 / 22.5,
                                fontWeight: FontWeight.w700,
                                color: _ink,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 9.1),
                        SizedBox(
                          height: 14,
                          child: Align(
                            alignment: Alignment.centerLeft,
                            child: Text(
                              logged ? '夸克网盘已连接' : '未登录，点这里扫码',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                height: 14 / 11,
                                color: _inkSub,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  // 云图标：墨迹 336.3..354.7 / y 145.3..159（比行中心高 4dp）
                  Padding(
                    padding: const EdgeInsets.only(right: 11, bottom: 8),
                    child: Icon(Icons.cloud_outlined, size: 20, color: _inkSub),
                  ),
                ],
              ),
            ),
            // ── 有效期（沃TV 卡里第二段：abs y 194.3，行高 16）──
            if (m != null && m.expireText.isNotEmpty) ...[
              const SizedBox(height: 10.5),
              SizedBox(
                height: 16,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '有效期至 ${m.expireText}',
                    style: TextStyle(
                        fontSize: 11, height: 16 / 11, color: _inkSub),
                  ),
                ),
              ),
              const SizedBox(height: 12.4),
              // 分隔线实测 abs y 222.7、#E1E4E8、1dp
              Container(height: 1, color: const Color(0xFFE1E4E8)),
              const SizedBox(height: 9.6),
            ],
            // ── 网盘空间（第三段：标题 233.3 / 轨 257.3 / 已用 269.3）──
            if (m != null && m.hasSpace) ...[
              SizedBox(
                height: 16,
                child: Row(
                  children: [
                    Text('网盘空间',
                        style: TextStyle(
                            fontSize: 11, height: 16 / 11, color: _inkSub)),
                    const Spacer(),
                    Text('${(m.ratio * 100).round()}%',
                        style: TextStyle(
                            fontSize: 11,
                            height: 16 / 11,
                            fontWeight: FontWeight.w600,
                            color: _ink)),
                  ],
                ),
              ),
              const SizedBox(height: 8),
              ClipRRect(
                borderRadius: BorderRadius.circular(2),
                child: LinearProgressIndicator(
                  // 沃TV 实测：轨 #CED3D8、高 4dp、y 257.3
                  value: m.ratio,
                  minHeight: 4,
                  backgroundColor: const Color(0xFFCED3D8),
                  valueColor: AlwaysStoppedAnimation<Color>(_ink),
                ),
              ),
              const SizedBox(height: 8),
              SizedBox(
                height: 16,
                child: Row(
                  children: [
                    Text('已用 ${m.usedText}',
                        style: TextStyle(
                            fontSize: 10.5,
                            height: 16 / 10.5,
                            color: _inkSub)),
                    const Spacer(),
                    Text('剩余 ${m.freeText}',
                        style: TextStyle(
                            fontSize: 10.5,
                            height: 16 / 10.5,
                            color: _inkSub)),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _tapAccount() async {
    // 未登录 → 直接扫码；已登录 → 弹换号 / 退出
    if (_info == null || _info!.nickname.isEmpty) {
      final ok = await showQuarkLogin(context);
      if (ok == true && mounted) {
        setState(() => _loading = true);
        await _load();
      }
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 18),
            Text(_info!.nickname,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style:
                    const TextStyle(fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 8),
            ListTile(
              leading: const Icon(Icons.swap_horiz),
              title: const Text('换一个夸克账号'),
              onTap: () async {
                Navigator.pop(c);
                final ok = await showQuarkLogin(context);
                if (ok == true && mounted) {
                  setState(() => _loading = true);
                  await _load();
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout),
              title: const Text('退出夸克账号'),
              onTap: () async {
                Navigator.pop(c);
                await PanAccount.instance.clear();
                if (mounted) setState(() => _info = null);
              },
            ),
            const SizedBox(height: 12),
          ],
        ),
      ),
    );
  }
}

/// 金色渐变 SVIP 小角标（与官方一致）。
class _VipBadge extends StatelessWidget {
  const _VipBadge({required this.text});
  final String text;

  @override
  Widget build(BuildContext context) {
    return Container(
      // 沃TV 实测（3× 放大裁图坐标反算）：药丸 29.3×12.4dp，右上角 x 62.3..91.7 /
      // y 130.9..143.3，深灰 #26282E 白字斜体，圆角 ~4，无描边。
      padding: const EdgeInsets.symmetric(horizontal: 4.5, vertical: 1.5),
      decoration: BoxDecoration(
        color: const Color(0xFF26282E),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: const TextStyle(
          fontSize: 8.5,
          height: 1.15,
          fontWeight: FontWeight.w800,
          fontStyle: FontStyle.italic,
          letterSpacing: 0.2,
          color: Colors.white,
        ),
      ),
    );
  }
}

class _Header extends StatefulWidget {
  const _Header();

  @override
  State<_Header> createState() => _HeaderState();
}

/// 2026-12-05（龙哥）：只保留**一套**登录 —— 夸克网盘。
///
/// 原来这里显示 AppSession（我们自己的邮箱账号），下面又挂一张夸克卡，
/// 两套登录摆一起，用户不知道该登哪个。现在整个页头就是夸克账号：
/// 头像 + 昵称 + 会员标签，点一下扫码换号 / 退出。
class _HeaderState extends State<_Header> {
  QuarkAccountInfo? _info;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final cookie = await PanAccount.instance.cookie();
    if (cookie.isEmpty) {
      if (mounted) setState(() => _loading = false);
      return;
    }
    final info = await QuarkQrLogin.accountOf(cookie);
    if (!mounted) return;
    setState(() {
      _info = info;
      _loading = false;
    });
  }

  Future<void> _tap() async {
    final info = _info;
    if (info == null) {
      final ok = await showQuarkLogin(context);
      if (ok == true && mounted) {
        setState(() => _loading = true);
        await _load();
      }
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(14))),
      builder: (c) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 18),
            Text(info.nickname.isEmpty ? '夸克网盘' : info.nickname,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 15, fontWeight: FontWeight.w600)),
            const SizedBox(height: 4),
            Text(
              info.member.isEmpty
                  ? '转存与播放使用这个账号'
                  : '${info.member.toUpperCase()} · 转存与播放使用这个账号',
              style:
                  const TextStyle(fontSize: 12.5, color: Color(0xFF888888)),
            ),
            const SizedBox(height: 16),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.refresh, size: 18),
              title: const Text('刷新账号', style: TextStyle(fontSize: 14)),
              onTap: () async {
                Navigator.pop(c);
                setState(() => _loading = true);
                await _load();
              },
            ),
            ListTile(
              leading: const Icon(Icons.swap_horiz, size: 18),
              title: const Text('扫码换号', style: TextStyle(fontSize: 14)),
              onTap: () async {
                Navigator.pop(c);
                final ok = await showQuarkLogin(context);
                if (ok == true && mounted) {
                  setState(() => _loading = true);
                  await _load();
                }
              },
            ),
            ListTile(
              leading: const Icon(Icons.logout, size: 18),
              title: const Text('退出夸克登录', style: TextStyle(fontSize: 14)),
              onTap: () async {
                Navigator.pop(c);
                await PanAccount.instance.clear();
                if (!mounted) return;
                setState(() => _info = null);
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                  content: Text('已退出夸克登录'),
                  duration: Duration(seconds: 2),
                  behavior: SnackBarBehavior.floating,
                ));
              },
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    final logged = info != null;
    return Padding(
      // 左 16（头像实测 x44）、右 22（齿轮墨迹右缘 1012）
      padding: const EdgeInsets.fromLTRB(16, 0, 22, 0),
      child: SizedBox(
        height: 68,
        child: Row(
          children: [
            GestureDetector(
              onTap: _tap,
              behavior: HitTestBehavior.opaque,
              child: _quarkAvatar(info),
            ),
            // 头像右缘 230 → 文字左缘 266，净距 36px = 13dp
            const SizedBox(width: 13),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _tap,
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            _loading
                                ? '读取账号…'
                                : logged
                                    ? (info.nickname.isEmpty
                                        ? '夸克网盘'
                                        : info.nickname)
                                    : '登录夸克网盘',
                            maxLines: 1,
                            softWrap: false,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 17.5,
                              height: 1.2,
                              fontWeight: FontWeight.w700,
                              color: _ink,
                            ),
                          ),
                        ),
                        if (logged && info.member.isNotEmpty) ...[
                          const SizedBox(width: 6),
                          // 2026-12-05 龙哥发来官方截图：真身是**金色渐变的
                          // SVIP 斜体小徽章**，没有夸克 logo、也不是 SUPER_VIP。
                          // 按官方样式重画（两份文件都要改：这里和
                          // quark_account_card.dart）。
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 5, vertical: 1.5),
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                begin: Alignment.topLeft,
                                end: Alignment.bottomRight,
                                colors: [Color(0xFFF8E2A8), Color(0xFFD9A047)],
                              ),
                              borderRadius: BorderRadius.circular(3),
                            ),
                            child: Text(
                              (() {
                                final m = info.member.toUpperCase();
                                // 'SUPER_VIP' 去掉下划线也不连续包含 'SVIP'，
                                // 所以要认 SUPER 前缀。
                                return (m.contains('SUPER') || m.contains('SVIP'))
                                    ? 'SVIP'
                                    : (m.isEmpty ? 'VIP' : m);
                              })(),
                              style: const TextStyle(
                                fontSize: 9.5,
                                height: 1.1,
                                fontWeight: FontWeight.w900,
                                fontStyle: FontStyle.italic,
                                letterSpacing: 0.4,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      logged ? '点这里扫码换号 / 退出' : '扫码登录后，搜到的资源才能转存播放',
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.2,
                        color: _inkSub,
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: () => _push(context, const MessageCenterPage()),
              behavior: HitTestBehavior.opaque,
              child: SizedBox(
                width: 21.5,
                height: 21.5,
                child:
                    CustomPaint(painter: _ChatBubblePainter(color: _topIcon)),
              ),
            ),
            const SizedBox(width: 13),
            GestureDetector(
              onTap: () => _push(context, const SettingsPage()),
              behavior: HitTestBehavior.opaque,
              child: Icon(Icons.settings_outlined,
                  size: 23.5, color: _topIcon),
            ),
          ],
        ),
      ),
    );
  }

  Widget _quarkAvatar(QuarkAccountInfo? info) {
    final url = info?.avatar ?? '';
    if (url.isEmpty) return const _Avatar(size: 68);
    return Container(
      width: 68,
      height: 68,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
      ),
      clipBehavior: Clip.antiAlias,
      child: Image.network(url,
          fit: BoxFit.cover,
          errorBuilder: (c, e, st) => const _Avatar(size: 68)),
    );
  }
}

/// 河豚 logo 头像。原图是一只河豚吉祥物，这里用同色系自绘一个圆形吉祥物，
/// 不搬运对方品牌资源（换成自家 logo 时只改这个 painter 即可）。
class _Avatar extends StatelessWidget {
  final double size;

  /// 夸克账号头像（2026-12-06 龙哥：要用账号真头像）。空串时回落自绘河豚。
  final String avatar;

  const _Avatar({this.size = 68, this.avatar = ''});

  @override
  Widget build(BuildContext context) {
    // 2026-12-05 龙哥：「头像框上下左右都有一条白边，把头像框缩小一点，
    // 外面套个边框」。
    //
    // 白边来自 `_PufferPainter` 里那圈白底盘 —— 鱼身只占 0.97r，
    // 剩下 3% 全是白的，看着就是四周脏脏的一条。现在改成：
    // 外层 `Container` 负责**白底 + 边框**，画笔只画鱼身（已删掉底盘）。
    // 再给 3dp 内边距，头像视觉上就「缩进去了」。
    final dark = AppTheme.spec.isDark;
    final av = avatar.trim();
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: dark ? const Color(0xFF1F2733) : Colors.white,
        border: Border.all(
          color: dark ? Colors.white24 : const Color(0xFFE3E3E3),
          width: 1.5,
        ),
      ),
      padding: const EdgeInsets.all(2.5),
      child: av.isEmpty
          ? CustomPaint(painter: _PufferPainter())
          : ClipOval(
              child: CachedNetworkImage(
                imageUrl: av,
                fit: BoxFit.cover,
                placeholder: (_, _) => CustomPaint(painter: _PufferPainter()),
                errorWidget: (_, _, _) =>
                    CustomPaint(painter: _PufferPainter()),
              ),
            ),
    );
  }
}

class _PufferPainter extends CustomPainter {
  const _PufferPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2;

    // 2026-12-05：白底盘 + 描边移到 `_Avatar` 的 Container 上了（那圈白边
    // 就是龙哥说的「上下左右一条白边」）。这里只画鱼身，不再自己铺底。

    // 底色：整个圆铺满浅蓝（否则删掉白底盘后中间会露出容器白底，
    // 鱼身和画布之间出现一道生硬的圆环）。
    canvas.drawCircle(c, r, Paint()..color = const Color(0xFFCDEFF9));

    // 浅蓝身体（参考图里鱼身直接顶到圆的边缘，几乎没有白边，所以取 0.97r）
    final bodyPaint = Paint()..color = const Color(0xFFCDEFF9);
    canvas.drawCircle(c.translate(0, r * 0.02), r * 0.97, bodyPaint);

    // 背刺：一圈小圆点（要留在身体内部，否则会戳出圆外）
    final spike = Paint()..color = const Color(0xFF8FD8EC);
    for (var i = 0; i < 16; i++) {
      final a = i * math.pi * 2 / 16;
      canvas.drawCircle(
        c.translate(math.cos(a) * r * 0.87, math.sin(a) * r * 0.87 + r * 0.02),
        r * 0.048,
        spike,
      );
    }

    // 白肚皮
    final belly = Rect.fromCenter(
      center: c.translate(-r * 0.05, r * 0.30),
      width: r * 1.02,
      height: r * 0.76,
    );
    canvas.drawOval(belly, Paint()..color = Colors.white);

    // 眼睛
    final eye = Paint()..color = const Color(0xFF20404F);
    canvas.drawCircle(c.translate(-r * 0.26, -r * 0.10), r * 0.075, eye);
    canvas.drawCircle(c.translate(r * 0.16, -r * 0.10), r * 0.075, eye);

    // 嘴：一小段弧
    final mouth = Paint()
      ..color = const Color(0xFF20404F)
      ..style = PaintingStyle.stroke
      ..strokeWidth = r * 0.05
      ..strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCenter(
          center: c.translate(-r * 0.05, r * 0.10), width: r * 0.22, height: r * 0.16),
      0.15,
      math.pi - 0.3,
      false,
      mouth,
    );

    // 左上的小气泡
    final bubble = Paint()
      ..color = Colors.white
      ..style = PaintingStyle.stroke
      ..strokeWidth = r * 0.05;
    canvas.drawCircle(c.translate(-r * 0.56, -r * 0.60), r * 0.10, bubble);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// 顶部「消息」图标：扁气泡 + 左下尾巴 + 一道横线（河豚原图就是带横线的气泡）
class _ChatBubblePainter extends CustomPainter {
  /// 笔画色。白皮 `#666666`、暗皮 `#B3DCEF`（由 `_topIcon` 传入）
  final Color color;

  const _ChatBubblePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final p = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = w * 0.081
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    // 气泡主体：x 2.1..21.4 / y 3.4..16.4（相对 23.5dp 盒）
    final rect = RRect.fromLTRBR(
      w * 0.089,
      w * 0.145,
      w * 0.911,
      w * 0.698,
      Radius.circular(w * 0.145),
    );
    canvas.drawRRect(rect, p);

    // 左下尾巴：两条短线组成的尖
    final tail = Path()
      ..moveTo(w * 0.255, w * 0.698)
      ..lineTo(w * 0.221, w * 0.855)
      ..lineTo(w * 0.400, w * 0.698);
    canvas.drawPath(tail, p);

    // 中间的横线
    canvas.drawLine(
      Offset(w * 0.272, w * 0.421),
      Offset(w * 0.719, w * 0.421),
      p,
    );
  }

  @override
  bool shouldRepaint(covariant _ChatBubblePainter oldDelegate) =>
      oldDelegate.color != color;
}

// ───────────────────────── 卡片 1：观看历史 ─────────────────────────

// 2026-12-07 U1：沃TV 这一屏不是 2 列网格，是**横滑行**（实测卡宽 233.3、
// 间距 13、左边距 21，第二张卡被屏幕右缘裁掉 —— 见 MEASURE-双端我的页-20261207.md）。
// 原来的 112×58.2dp 小卡与 `_kTileBlockH` 一并作废，尺寸改走 `_kCard*` 常量。

class _WatchHistoryCard extends StatelessWidget {
  const _WatchHistoryCard();

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: HistoryStore.revision,
      builder: (context, _, _) {
        final items = HistoryStore.aggregated().take(20).toList();
        if (items.isEmpty) return const _EmptyHistory();
        // 2026-12-07 U1：改成横滑（原 2 列网格）——沃TV 实测卡宽 233.3、间距 13、
        // 左边距 21、无右边距（第二张卡被右缘裁切）。
        return SizedBox(
          height: _kHistBlockH,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.only(left: _kEdgeL),
            itemCount: items.length,
            separatorBuilder: (_, _) => const SizedBox(width: _kCardGapX),
            itemBuilder: (_, i) => SizedBox(
              width: _kCardW,
              child: _HistoryTile(item: items[i]),
            ),
          ),
        );
      },
    );
  }
}

/// 没有历史时占位：高度与封面行一致，避免整页跳动
class _EmptyHistory extends StatelessWidget {
  const _EmptyHistory();

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: _kHistBlockH,
      child: Padding(
        padding: const EdgeInsets.only(left: _kEdgeL),
        child: Align(
          alignment: Alignment.topLeft,
          child: Text(
            '还没有观看记录',
            style: TextStyle(fontSize: 12, height: 1.2, color: _inkSub),
          ),
        ),
      ),
    );
  }
}

class _HistoryTile extends StatelessWidget {
  final HistoryItem item;

  const _HistoryTile({required this.item});

  String get _stamp {
    final ms = item.positionMs > 0 ? item.positionMs : item.durationMs;
    if (ms <= 0) return '';
    final s = (ms / 1000).round();
    return '${(s ~/ 60).toString().padLeft(2, '0')}:'
        '${(s % 60).toString().padLeft(2, '0')}';
  }

  /// 时长 m:ss（沃TV 文案用，分钟不补零）
  String get _mc {
    final ms = item.positionMs > 0 ? item.positionMs : item.durationMs;
    if (ms <= 0) return '0:00';
    final s = (ms / 1000).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  /// 历史条目没存封面时，用片名去本地目录库捞一张
  /// （2026-12-05 龙哥：封面别空着）。
  String get _cover {
    if (item.cover.isNotEmpty) return item.cover;
    final hit = CatalogStore.instance.search(item.name, limit: 1);
    return hit.isEmpty ? '' : hit.first.cover;
  }

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      // 2026-12-06 龙哥：观看记录点卡片要**直接播**，不要再进详情页。
      // 带上历史进度（positionMs）续播。
      onTap: () => _push(
        context,
        PlayerPage(
          vodId: item.id,
          title: item.name,
          cover: item.cover,
          epIndex: item.epIndex,
          startAt: item.positionMs > 0
              ? Duration(milliseconds: item.positionMs)
              : null,
        ),
      ),
      behavior: HitTestBehavior.opaque,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 2026-12-05：宽度由网格决定（原来是固定 _kTileW 的横滑卡），
          // 所以封面改用 AspectRatio(16:9) 自适应。
          AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(
              children: [
                Positioned.fill(
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    // 2026-12-07 海报修复：`_cover` 空的时候交给 `_CoverImage`
                    // 去异步回填（目录 → 搜索索引 → 豆瓣），不再直接画灰块。
                    child: _CoverImage(title: item.name, known: item.cover),
                  ),
                ),
                // 时间戳压在封面右下
                if (_stamp.isNotEmpty)
                  Positioned(
                    right: 4.7,
                    bottom: 6.2,
                    child: Text(
                      _stamp,
                      style: const TextStyle(
                        fontSize: 12,
                        height: 1.0,
                        color: Colors.white,
                        shadows: [
                          Shadow(color: Color(0xCC000000), blurRadius: 4),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 5.5),
          Row(
            children: [
              _typeTag(_typeLabel(item.id, item.name)),
              Expanded(
                child: Text(
                  item.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      fontSize: 15,
                      height: 21 / 15,
                      fontWeight: FontWeight.w600,
                      color: _ink),
                ),
              ),
            ],
          ),
          const SizedBox(height: 3),
          // 沃TV 文案是「01 · 已观看 0:32」（集号两位、时长 m:ss，分钟不补零）
          Text(
            '${(item.epIndex + 1).toString().padLeft(2, '0')} · 已观看 $_mc',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, height: 16 / 12, color: _inkSub),
          ),
        ],
      ),
    );
  }
}

// ───────────────────────── 卡片 2：四宫格 ─────────────────────────

class _QuickGrid extends StatelessWidget {
  const _QuickGrid();

  @override
  Widget build(BuildContext context) {
    // 2026-12-08 体检 A5-2：纯本机包没有服务端，下载链路连「分片地址」都拼不出来
    // （`download_manager._fetchSeg` 会直接拒绝相对路径），点进去只会看到失败。
    // 判据用现成的 `Api.hasServer`，不新造开关：没有服务端就不画这颗入口。
    final bool hasServer = Api.hasServer;
    final items = [
      // 图标形状按参考图挑：分享是「带弧尾的箭头」(shortcut)、反馈是「方框+铅笔」(edit_square)，
      // 不是 ios_share（方框+上箭头）和 edit_outlined（光一支笔）
      (icon: Icons.star_border, label: '我的收藏', onTap: () => _push(context, const FavPage())),
      if (hasServer)
        (icon: Icons.file_download_outlined, label: '离线缓存', onTap: () => _push(context, const OfflinePage())),
      (icon: Icons.shortcut, label: '分享好友', onTap: () {
        ShareHelper.shareApp(context);
      }),
      (icon: Icons.edit_square, label: '意见反馈', onTap: () => _push(context, const FeedbackPage())),
    ];
    return Container(
      height: 84,
      margin: const EdgeInsets.symmetric(horizontal: 17),
      decoration: BoxDecoration(
        color: _cardFill,
        borderRadius: BorderRadius.circular(_kCardRadius),
        boxShadow: _kCardShadow,
      ),
      child: Row(
        children: [
          for (final e in items)
            Expanded(
              child: GestureDetector(
                onTap: e.onTap,
                behavior: HitTestBehavior.opaque,
                child: Padding(
                  // 图标墨迹顶 887px → 卡顶 822px = 23.6dp，24dp 图标盒 → 上内边距 20dp
                  padding: const EdgeInsets.only(top: 20),
                  child: Column(
                    children: [
                      // 白皮实测图标是主题红 #FF1C1C（旧青皮才是 #3E6D82）
                      Icon(e.icon, size: 24, color: _lineIcon),
                      const SizedBox(height: 5.5),
                      Text(
                        e.label,
                        // 白皮实测文字 (51,51,51)
                        style: TextStyle(
                          fontSize: 14,
                          height: 1.2,
                          color: _ink,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

// ───────────────────────── 卡片 3：更多 ─────────────────────────

class _MoreCard extends StatelessWidget {
  const _MoreCard();

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 17),
      // 上 14.3：`更多` 墨迹顶距卡顶 47px = 17dp（14sp 字在行盒里有 ~2.7dp 基线偏移）
      padding: const EdgeInsets.fromLTRB(16, 14.3, 16, 25.6),
      decoration: BoxDecoration(
        color: _cardFill,
        borderRadius: BorderRadius.circular(_kCardRadius),
        boxShadow: _kCardShadow,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '更多',
            style: TextStyle(
              fontSize: 14,
              height: 1.2,
              fontWeight: FontWeight.w600,
              // 白皮实测标题墨迹 (102,102,102)
              color: _inkSub,
            ),
          ),
          // 标题墨迹底 1197 → 图标顶 1229 = 10.2dp
          const SizedBox(height: 10.2),
          Row(
            children: [
              Expanded(
                child: _MoreItem(
                  icon: _MoreKind.theme,
                  label: '主题切换',
                  onTap: () => _push(context, const ThemeCenterPage()),
                ),
              ),
              Expanded(
                child: _MoreItem(
                  icon: _MoreKind.bell,
                  label: '消息中心',
                  onTap: () => _push(context, const MessageCenterPage()),
                ),
              ),
              Expanded(
                child: _MoreItem(
                  icon: _MoreKind.telegram,
                  label: 'TG飞机群',
                  onTap: () => _openConfigured(
                      context, () => AppConfig.tgUrl, 'TG 群链接'),
                ),
              ),
              Expanded(
                child: _MoreItem(
                  icon: _MoreKind.web,
                  label: '官网',
                  onTap: () =>
                      _openConfigured(context, () => AppConfig.siteUrl, '官网'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

enum _MoreKind { theme, bell, telegram, web }

/// 「更多」四宫格：白色圆角方块（28dp）+ 彩色图标。
///
/// 河豚这四格用的是**位图 logo**（调色盘、黄铃铛、Telegram 蓝底纸飞机、
/// 河豚观影图标）。品牌 logo 不便搬运，这里按实测配色自绘等价图形：
/// - 主题切换：红/蓝/绿三段圆环 + 中间调色点
/// - 消息中心：`#FDD128` 铃铛
/// - TG飞机群：`#2AABEE` 圆底 + 白色纸飞机
/// - 官网：浅青底 + 地球
class _MoreItem extends StatelessWidget {
  final _MoreKind icon;
  final String label;

  /// 四格都已接线：主题切换/消息中心走站内页，TG/官网由后端 config 下发地址
  final VoidCallback? onTap;

  const _MoreItem({required this.icon, required this.label, this.onTap});

  @override
  Widget build(BuildContext context) {
    final content = Column(
      children: [
        SizedBox(
          width: 28,
          height: 28,
          child: ClipRRect(
            // 实测参考图是「接近直角的白方块」（圆角约 4dp），不是圆角胶囊。
            // 白皮上卡片本身就是白的，白方块看不出来也没必要，直接画彩色 glyph。
            borderRadius: BorderRadius.circular(4.5),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: AppTheme.spec.isDark ? Colors.white : Colors.transparent,
              ),
              child: Center(child: _glyph()),
            ),
          ),
        ),
        // 图标底 → 文字墨迹顶：3dp
        const SizedBox(height: 3),
        Text(
          label,
          style: TextStyle(
            fontSize: 14,
            height: 1.2,
            color: _ink,
          ),
        ),
      ],
    );
    final tap = onTap;
    if (tap == null) return content;
    return GestureDetector(
      onTap: tap,
      behavior: HitTestBehavior.opaque,
      child: content,
    );
  }

  Widget _glyph() {
    switch (icon) {
      case _MoreKind.theme:
        return const SizedBox.expand(
          child: CustomPaint(painter: _ThemePainter()),
        );
      case _MoreKind.bell:
        return const Icon(Icons.notifications,
            size: 19, color: Color(0xFFFDD128));
      case _MoreKind.telegram:
        // 参考图里蓝色圆是**顶满整格**的（不是内嵌小圆）
        return Container(
          width: 28,
          height: 28,
          decoration: const BoxDecoration(
            color: Color(0xFF2AABEE),
            shape: BoxShape.circle,
          ),
          child: const Icon(Icons.send, size: 16, color: Colors.white),
        );
      case _MoreKind.web:
        // 官网：参考图是自家吉祥物 logo。这里复用头像的河豚 painter（同一套品牌）
        return const SizedBox(
          width: 24,
          height: 24,
          child: CustomPaint(painter: _PufferPainter()),
        );
    }
  }
}

/// 「主题切换」图标：三段彩色圆弧 + 中心调色盘
class _ThemePainter extends CustomPainter {
  const _ThemePainter();

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width * 0.34;
    final stroke = size.width * 0.15;
    final rect = Rect.fromCircle(center: c, radius: r);

    void arc(Color color, double start, double sweep) {
      canvas.drawArc(
        rect,
        start,
        sweep,
        false,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.butt,
      );
    }

    // 实测配色：红 #F4413C / 蓝 #2E86FF / 绿 #3BD35B，三段之间留缺口
    arc(const Color(0xFFF4413C), math.pi * 0.62, math.pi * 0.52);
    arc(const Color(0xFF2E86FF), -math.pi * 0.46, math.pi * 0.44);
    arc(const Color(0xFF3BD35B), math.pi * 0.14, math.pi * 0.44);

    // 中心白盘 + 三颗调色点
    canvas.drawCircle(c, size.width * 0.20, Paint()..color = Colors.white);
    canvas.drawCircle(c.translate(-size.width * 0.06, -size.width * 0.02),
        size.width * 0.035, Paint()..color = const Color(0xFFF4413C));
    canvas.drawCircle(c.translate(size.width * 0.05, -size.width * 0.07),
        size.width * 0.03, Paint()..color = const Color(0xFFFFC107));
    canvas.drawCircle(c.translate(size.width * 0.07, size.width * 0.05),
        size.width * 0.03, Paint()..color = const Color(0xFF3BD35B));
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

void _push(BuildContext context, Widget page) {
  Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
}

/// 「更多」卡里的外链入口（TG 飞机群 / 官网）。
///
/// 地址由后端 `data/app_config.json` 下发，**客户端不写死任何域名**：
/// 没配置就提示「尚未配置」，配了就复制到剪贴板（不引入 url_launcher，
/// 少一个平台通道就少一处崩溃面）。
/// 这里读的是点击时的值而不是 build 时的值 —— 冷启动时配置可能还没回来，
/// `_MoreItem` 是 const，拿不到更新后的字段。
Future<void> _openConfigured(
  BuildContext context,
  String Function() pick,
  String label,
) async {
  await AppConfig.ensureLoaded();
  if (!context.mounted) return;
  final url = pick().trim();
  if (url.isEmpty) {
    ScaffoldMessenger.of(context)
      ..removeCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          content: Text('$label尚未配置'),
          behavior: SnackBarBehavior.floating,
          duration: const Duration(seconds: 2),
        ),
      );
    return;
  }
  await toastCopy(context, url, label);
}