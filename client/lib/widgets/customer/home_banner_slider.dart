import 'dart:async';
import 'package:flutter/material.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

/// Customer Home banner — auto-sliding images from the admin panel
/// (ip_app_sliders, placement = home), the same way as the login slides.
///
/// - Peek carousel: the centre banner takes 86% of the width and the
///   previous / next ones show a little at the sides, slightly smaller,
///   growing as they slide into the centre. Place it WITHOUT the page's side
///   padding so the side banners reach the screen edges.
/// - Shown only when the admin has home banners; otherwise (none, no
///   internet) nothing at all — the section is hidden.
/// - Shape follows the images' own size (1080×540 → 2:1), so they aren't cut.
/// - Every 3.5 s to the next one, endless forward loop, paused while touched.
/// - Dots inside the banner, bottom centre. Title / subtitle over the image
///   when set. No tap action (like login).
/// - Reloads when [reloadTick] changes (Home's pull-to-refresh).
class HomeBannerSlider extends StatefulWidget {
  final int reloadTick;
  const HomeBannerSlider({super.key, this.reloadTick = 0});

  @override
  State<HomeBannerSlider> createState() => _HomeBannerSliderState();
}

class _HomeBannerSliderState extends State<HomeBannerSlider> {
  static const int _loopStart = 10000;
  static const double _viewport = 0.86;   // centre banner's share of the width
  static const double _gap = 8;           // space between banners
  static const double _sideScale = 0.92;  // size of the peeking banners

  final PageController _controller = PageController(initialPage: _loopStart, viewportFraction: _viewport);
  int _page = _loopStart;
  Timer? _timer;
  List<Map<String, dynamic>> _slides = const [];
  final Set<int> _broken = {};   // slider_ids whose image failed — skipped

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
    final rows = await ApiService.getSliders('home');
    if (!mounted) return;
    setState(() {
      _slides = rows;
      _broken.clear();
    });
    _startTimer();
  }

  void _startTimer() {
    _timer?.cancel();
    if (_visible.length < 2) return;
    _timer = Timer.periodic(const Duration(milliseconds: 3500), (_) {
      if (!mounted || !_controller.hasClients) return;
      _controller.nextPage(duration: const Duration(milliseconds: 450), curve: Curves.easeInOut);
    });
  }

  void _markBroken(int id) {
    if (_broken.contains(id)) return;
    // After the frame — an image error is reported while building.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      setState(() => _broken.add(id));
      _startTimer();
    });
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

  // 1.0 for the banner in the centre, down to _sideScale for the side ones.
  double _scaleFor(int i) {
    final page = _controller.hasClients && _controller.position.haveDimensions
        ? (_controller.page ?? _page.toDouble())
        : _page.toDouble();
    return (1 - (page - i).abs() * (1 - _sideScale)).clamp(_sideScale, 1.0);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final slides = _visible;
    if (slides.isEmpty) return const SizedBox.shrink();   // nothing to show → hidden

    // The banners' own shape (default 2:1).
    final w = (slides.first['width'] as num?)?.toDouble() ?? 1080;
    final h = (slides.first['height'] as num?)?.toDouble() ?? 540;
    final ratio = (w > 0 && h > 0) ? w / h : 2.0;
    final index = _page % slides.length;
    final many = slides.length > 1;

    return Padding(
      padding: const EdgeInsets.only(top: 14),
      child: LayoutBuilder(builder: (_, box) {
        // Height of one banner = its width (86% minus the gap) / its ratio.
        final height = (box.maxWidth * _viewport - _gap) / ratio;
        return SizedBox(
          height: height,
          child: Listener(
            onPointerDown: (_) => _timer?.cancel(),
            onPointerUp: (_) => _startTimer(),
            onPointerCancel: (_) => _startTimer(),
            child: PageView.builder(
              controller: _controller,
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
  final double textBottom;   // above the dots when there are several banners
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
