import 'dart:async';
import 'package:flutter/material.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/services/api_service.dart';
import 'package:microlab/widgets/customer/cx_widgets.dart';

/// Customer Home banner — auto-sliding images from the admin panel
/// (ip_app_sliders, placement = home), the same way as the login slides.
///
/// - Shown only when the admin has home banners; otherwise (none, no
///   internet) nothing at all — the section is hidden.
/// - Shape follows the images' own size (1080×540 → 2:1), so they aren't cut.
/// - Every 3.5 s to the next one, endless forward loop, paused while touched.
/// - Title / subtitle over the image when set. No tap action (like login).
/// - Reloads when [reloadTick] changes (Home's pull-to-refresh).
class HomeBannerSlider extends StatefulWidget {
  final int reloadTick;
  const HomeBannerSlider({super.key, this.reloadTick = 0});

  @override
  State<HomeBannerSlider> createState() => _HomeBannerSliderState();
}

class _HomeBannerSliderState extends State<HomeBannerSlider> {
  static const int _loopStart = 10000;
  final PageController _controller = PageController(initialPage: _loopStart);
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

    return Padding(
      padding: const EdgeInsets.only(top: CxSpace.xxl),
      child: Column(
        children: [
          AspectRatio(
            aspectRatio: ratio,
            child: ClipRRect(
              borderRadius: CxRadius.lgAll,
              child: Listener(
                onPointerDown: (_) => _timer?.cancel(),
                onPointerUp: (_) => _startTimer(),
                onPointerCancel: (_) => _startTimer(),
                child: PageView.builder(
                  controller: _controller,
                  itemCount: slides.length < 2 ? 1 : null,
                  onPageChanged: (i) => setState(() => _page = i),
                  itemBuilder: (_, i) => _BannerPage(
                    slide: slides[i % slides.length],
                    fit: _fitFor(slides[i % slides.length]['fit_mode'] as String?),
                    alignment: _alignmentFor(slides[i % slides.length]['crop_position'] as String?),
                    onBroken: _markBroken,
                  ),
                ),
              ),
            ),
          ),
          if (slides.length > 1) ...[
            const SizedBox(height: 10),
            AnimatedSmoothIndicator(
              activeIndex: index,
              count: slides.length,
              effect: const ExpandingDotsEffect(
                dotHeight: 6,
                dotWidth: 6,
                expansionFactor: 3,
                spacing: 5,
                activeDotColor: AppColors.brandGreen,
                dotColor: Color(0x442A9D5C),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _BannerPage extends StatelessWidget {
  final Map<String, dynamic> slide;
  final BoxFit fit;
  final Alignment alignment;
  final void Function(int id) onBroken;
  const _BannerPage({required this.slide, required this.fit, required this.alignment, required this.onBroken});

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
            bottom: 12,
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
