import 'package:flutter/material.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

/// Customer Home banner — manually-navigated images from the admin panel
/// (ip_app_sliders, placement = home).
///
/// - Peek carousel: centre banner 86% wide, side banners peek slightly smaller.
/// - Arrows (‹ ›) over the left/right edges for manual navigation.
/// - Dots inside the banner, bottom centre.
/// - Height capped at 160 px regardless of the image's own ratio.
/// - Reloads when [reloadTick] changes (Home's pull-to-refresh).
class HomeBannerSlider extends StatefulWidget {
  final int reloadTick;
  const HomeBannerSlider({super.key, this.reloadTick = 0});

  @override
  State<HomeBannerSlider> createState() => _HomeBannerSliderState();
}

class _HomeBannerSliderState extends State<HomeBannerSlider> {
  static const int _loopStart = 10000;
  static const double _viewport = 0.86;
  static const double _gap = 8;
  static const double _sideScale = 0.92;
  static const double _maxHeight = 160;

  final PageController _controller = PageController(initialPage: _loopStart, viewportFraction: _viewport);
  int _page = _loopStart;
  List<Map<String, dynamic>> _slides = const [];
  final Set<int> _broken = {};

  List<Map<String, dynamic>> get _visible =>
      _slides.where((s) => !_broken.contains(s['slider_id'])).toList();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant HomeBannerSlider old) {
    super.didUpdateWidget(old);
    if (old.reloadTick != widget.reloadTick) _load();
  }

  Future<void> _load() async {
    final List<Map<String, dynamic>> rows;
    try {
      rows = await ApiService.getSlidersOrThrow('home');
    } catch (_) {
      return; // keep the banners already shown
    }
    if (!mounted) return;
    setState(() {
      _slides = rows;
      _broken.clear();
    });
  }

  void _markBroken(int id) {
    if (_broken.contains(id)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _broken.add(id));
    });
  }

  void _prev() {
    _controller.previousPage(duration: const Duration(milliseconds: 350), curve: Curves.easeInOut);
  }

  void _next() {
    _controller.nextPage(duration: const Duration(milliseconds: 350), curve: Curves.easeInOut);
  }

  static BoxFit _fitFor(String? mode) => switch ((mode ?? '').toLowerCase()) {
        'fit' || 'contain' => BoxFit.contain,
        'stretch' || 'fill' => BoxFit.fill,
        _ => BoxFit.cover,
      };

  static Alignment _alignmentFor(String? pos) => switch ((pos ?? '').toLowerCase()) {
        'top' => Alignment.topCenter,
        'bottom' => Alignment.bottomCenter,
        'left' => Alignment.centerLeft,
        'right' => Alignment.centerRight,
        _ => Alignment.center,
      };

  double _scaleFor(int i) {
    final page = _controller.hasClients && _controller.position.haveDimensions
        ? (_controller.page ?? _page.toDouble())
        : _page.toDouble();
    return (1 - (page - i).abs() * (1 - _sideScale)).clamp(_sideScale, 1.0);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slides = _visible;
    if (slides.isEmpty) return const SizedBox.shrink();

    final w = (slides.first['width'] as num?)?.toDouble() ?? 1080;
    final h = (slides.first['height'] as num?)?.toDouble() ?? 540;
    final ratio = (w > 0 && h > 0) ? w / h : 2.0;
    final index = _page % slides.length;
    final many = slides.length > 1;

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: LayoutBuilder(builder: (_, box) {
        final rawHeight = (box.maxWidth * _viewport - _gap) / ratio;
        final height = rawHeight.clamp(0.0, _maxHeight);
        return SizedBox(
          height: height,
          child: Stack(
            children: [
              PageView.builder(
                controller: _controller,
                physics: const NeverScrollableScrollPhysics(),
                itemCount: many ? null : 1,
                onPageChanged: (i) => setState(() => _page = i),
                itemBuilder: (_, i) {
                  final slide = slides[i % slides.length];
                  return AnimatedBuilder(
                    animation: _controller,
                    builder: (_, child) => Transform.scale(scale: _scaleFor(i), child: child),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: _gap / 2),
                      child: ClipRRect(
                        borderRadius: CxRadius.lgAll,
                        child: Stack(fit: StackFit.expand, children: [
                          _BannerPage(
                            slide: slide,
                            fit: _fitFor(slide['fit_mode'] as String?),
                            alignment: _alignmentFor(slide['crop_position'] as String?),
                            onBroken: _markBroken,
                            textBottom: many ? 26 : 12,
                          ),
                          // Dots inside the banner, bottom centre.
                          if (many)
                            Positioned(
                              left: 0,
                              right: 0,
                              bottom: 8,
                              child: Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
                                  decoration: BoxDecoration(
                                    color: Colors.black.withValues(alpha: 0.22),
                                    borderRadius: CxRadius.pill,
                                  ),
                                  child: AnimatedSmoothIndicator(
                                    activeIndex: index,
                                    count: slides.length,
                                    effect: const ExpandingDotsEffect(
                                      dotHeight: 6,
                                      dotWidth: 6,
                                      expansionFactor: 3,
                                      spacing: 5,
                                      activeDotColor: Colors.white,
                                      dotColor: Color(0x88FFFFFF),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ]),
                      ),
                    ),
                  );
                },
              ),

              // Left arrow
              if (many)
                Positioned(
                  left: 4,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: GestureDetector(
                      onTap: _prev,
                      child: Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.30),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.chevron_left_rounded, color: Colors.white, size: 20),
                      ),
                    ),
                  ),
                ),

              // Right arrow
              if (many)
                Positioned(
                  right: 4,
                  top: 0,
                  bottom: 0,
                  child: Center(
                    child: GestureDetector(
                      onTap: _next,
                      child: Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.30),
                          shape: BoxShape.circle,
                        ),
                        child: const Icon(Icons.chevron_right_rounded, color: Colors.white, size: 20),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      }),
    );
  }
}

class _BannerPage extends StatelessWidget {
  final Map<String, dynamic> slide;
  final BoxFit fit;
  final Alignment alignment;
  final void Function(int id) onBroken;
  final double textBottom;
  const _BannerPage({
    required this.slide,
    required this.fit,
    required this.alignment,
    required this.onBroken,
    this.textBottom = 12,
  });

  @override
  Widget build(BuildContext context) {
    final title = (slide['title'] as String?)?.trim() ?? '';
    final subtitle = (slide['subtitle'] as String?)?.trim() ?? '';
    final hasText = title.isNotEmpty || subtitle.isNotEmpty;

    return Stack(
      fit: StackFit.expand,
      children: [
        Image.network(
          slide['image_url'] as String,
          fit: fit,
          alignment: alignment,
          loadingBuilder: (_, child, progress) =>
              progress == null ? child : const ColoredBox(color: AppColors.brandGreenSurface),
          errorBuilder: (_, __, ___) {
            onBroken(slide['slider_id'] as int);
            return const ColoredBox(color: AppColors.brandGreenSurface);
          },
        ),
        if (hasText)
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Colors.black38],
                stops: [0.45, 1.0],
              ),
            ),
          ),
        if (hasText)
          Positioned(
            left: 16,
            right: 16,
            bottom: textBottom,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (title.isNotEmpty)
                  Text(title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 15.5,
                        fontWeight: FontWeight.w600,
                        color: Colors.white,
                        height: 1.25,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 1))],
                      )),
                if (subtitle.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(subtitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 12,
                        color: Colors.white,
                        shadows: [Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 1))],
                      )),
                ],
              ],
            ),
          ),
      ],
    );
  }
}
