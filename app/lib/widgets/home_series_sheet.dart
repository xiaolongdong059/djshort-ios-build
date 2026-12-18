import 'package:flutter/material.dart';

import '../domain/models/home_series.dart';
import 'home_feed_overlays.dart';

class HomeSeriesSheet extends StatefulWidget {
  const HomeSeriesSheet({
    super.key,
    required this.items,
    required this.onClose,
    required this.onPlay,
    required this.onFavorite,
    required this.isFavorite,
    required this.imageUrl,
    this.novel = '',
  });

  final List<HomeSeriesItem> items;
  final String novel;
  final VoidCallback onClose;
  final ValueChanged<HomeSeriesItem> onPlay;
  final Future<void> Function(HomeSeriesItem) onFavorite;
  final bool Function(int) isFavorite;
  final String Function(String) imageUrl;

  @override
  State<HomeSeriesSheet> createState() => _HomeSeriesSheetState();
}

class _HomeSeriesSheetState extends State<HomeSeriesSheet> {
  final Set<int> _saving = {};
  double _dragOffset = 0;
  bool _dragging = false;
  double _listPull = 0;
  bool _closing = false;

  void _close() {
    if (_closing) return;
    _closing = true;
    widget.onClose();
  }

  void _dragUpdate(DragUpdateDetails details) {
    setState(() {
      _dragging = true;
      _dragOffset = (_dragOffset + details.delta.dy).clamp(
        0.0,
        HomeFeedMetrics.sheetHeight(MediaQuery.sizeOf(context).height),
      );
    });
  }

  void _dragEnd(DragEndDetails details) {
    if (_dragOffset > 80 || details.velocity.pixelsPerSecond.dy > 700) {
      _close();
    } else {
      setState(() {
        _dragging = false;
        _dragOffset = 0;
      });
    }
  }

  Future<void> _favorite(HomeSeriesItem item) async {
    if (!_saving.add(item.id)) return;
    setState(() {});
    try {
      await widget.onFavorite(item);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.maybeOf(context)
            ?.showSnackBar(const SnackBar(content: Text('收藏失败，请重试')));
      }
    } finally {
      _saving.remove(item.id);
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) => Align(
    alignment: Alignment.bottomCenter,
    child: AnimatedContainer(
      duration: Duration(milliseconds: _dragging ? 0 : 180),
      transform: Matrix4.translationValues(0, _dragOffset, 0),
      height: HomeFeedMetrics.sheetHeight(MediaQuery.sizeOf(context).height),
      child: Material(
        key: const ValueKey('home-series-panel'),
        color: Colors.white,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: Column(
          children: [
            GestureDetector(
              key: const ValueKey('home-series-handle'),
              behavior: HitTestBehavior.opaque,
              onVerticalDragUpdate: _dragUpdate,
              onVerticalDragEnd: _dragEnd,
              onVerticalDragCancel: () => setState(() {
                _dragging = false;
                _dragOffset = 0;
              }),
              child: SizedBox(
                height: 28,
                width: double.infinity,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    margin: const EdgeInsets.only(top: 8),
                    width: 36,
                    height: 4,
                    decoration: BoxDecoration(
                      color: const Color(0xFFE5E5E5),
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
            ),
            Expanded(
              child: NotificationListener<ScrollNotification>(
                onNotification: (notification) {
                  if (notification.depth != 0) return false;
                  if (notification is ScrollStartNotification ||
                      notification is ScrollEndNotification) {
                    _listPull = 0;
                  } else if (notification is OverscrollNotification &&
                      notification.dragDetails != null &&
                      notification.metrics.pixels <=
                          notification.metrics.minScrollExtent &&
                      notification.overscroll < 0) {
                    _listPull -= notification.overscroll;
                    if (_listPull > 80) _close();
                  } else if (notification is ScrollUpdateNotification &&
                      (notification.scrollDelta ?? 0) > 0) {
                    _listPull = 0;
                  }
                  return false;
                },
                child: ListView(
                  key: const ValueKey('home-series-list'),
                  physics: const ClampingScrollPhysics(),
                  padding: EdgeInsets.fromLTRB(
                    16,
                    0,
                    16,
                    MediaQuery.viewPaddingOf(context).bottom + 16,
                  ),
                  children: [
                    if (widget.novel.trim().isNotEmpty) ...[
                      Container(
                        key: const ValueKey('home-series-novel'),
                        height: 36,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF7F7F7),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Row(
                          children: [
                            const Icon(
                              Icons.menu_book_outlined,
                              size: 14,
                              color: Color(0xFF333333),
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                '原著小说《${widget.novel}》',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFF333333),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(height: 20),
                    ],
                    const Text(
                      '系列剧',
                      key: ValueKey('home-series-heading'),
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF1A1A1A),
                      ),
                    ),
                    const SizedBox(height: 24),
                    for (final item in widget.items) _row(item),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _row(HomeSeriesItem item) {
    final cover = widget.imageUrl(item.cover);
    final favorite = widget.isFavorite(item.id);
    return Padding(
      padding: const EdgeInsets.only(bottom: 20),
      child: SizedBox(
        height: 98,
        child: Row(
          children: [
            GestureDetector(
              onTap: () => widget.onPlay(item),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: SizedBox(
                  key: ValueKey('home-series-cover-${item.id}'),
                  width: 208 / 3,
                  height: 98,
                  child: cover.isEmpty
                      ? const ColoredBox(color: Color(0xFFEDEDED))
                      : Image.network(
                          cover,
                          fit: BoxFit.cover,
                          errorBuilder: (_, error, stack) =>
                              const ColoredBox(color: Color(0xFFEDEDED)),
                        ),
                ),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => widget.onPlay(item),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Text(
                      item.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: Color(0xFF1A1A1A),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      [
                        item.season,
                        item.remark,
                      ].where((text) => text.isNotEmpty).join(' · '),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Color(0xFF999999),
                      ),
                    ),
                    if (item.tags.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Text(
                        item.tags.join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          color: Color(0xFF999999),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(width: 8),
            GestureDetector(
              onTap: _saving.contains(item.id) ? null : () => _favorite(item),
              child: Container(
                key: ValueKey('home-series-favorite-${item.id}'),
                width: 60,
                height: 28,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: favorite
                      ? const Color(0xFFF7F7F7)
                      : const Color(0xFFFFF0E5),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  favorite ? '已收藏' : '收藏',
                  style: const TextStyle(
                    fontSize: 12,
                    color: Color(0xFFEF8A3A),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
