import 'dart:async';
import 'package:flutter/material.dart';
import 'package:smooth_page_indicator/smooth_page_indicator.dart';
import 'package:microlab/theme/app_theme.dart';
import 'package:microlab/services/api_service.dart';
import 'login_screen.dart';

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  // Endless forward loop: a large virtual page count, page i shows slide
  // i % n — after the last slide comes the first again, without rewinding.
  static const int _loopStart = 10000;
  final PageController _pageController = PageController(initialPage: _loopStart);
  int _page = _loopStart;
  Timer? _autoSlideTimer;

  // Must match _UCurveClipper's `depth` in login_screen.dart — that clip path
  // reveals this many pixels of whatever sits behind the login panel's top
  // center, so the slide image is sized taller by exactly this much to fill
  // that reveal with photo content instead of flat background color.
  static const double curveDepth = 52.0;

  // Shown straight away, and kept when the admin has no login slides or the
  // server can't be reached — the login screen never shows an empty area.
  static const List<_Slide> _builtIn = [
    _Slide(
      title: 'Book a blood test\nfrom home',
      bgColor: Color(0xFFE8F5F1),
      assetPath: 'assets/onboarding/onboarding_1.jpg',
    ),
    _Slide(
      title: 'Verified phlebotomists\nat your door',
      bgColor: Color(0xFFEEF4FB),
      assetPath: 'assets/onboarding/onboarding_2.jpg',
    ),
    _Slide(
      title: 'Fast results,\nright to you',
      bgColor: Color(0xFFFEF6EE),
      assetPath: 'assets/onboarding/onboarding_3.jpg',
    ),
  ];

  List<_Slide> _slides = _builtIn;

  int get _index => _page % _slides.length;
  Color get _currentBg => _slides[_index].bgColor;

  @override
  void initState() {
    super.initState();
    _startAutoSlide();
    _loadAdminSlides();
  }

  // Login slides from the admin panel (ip_app_sliders, placement = login).
  Future<void> _loadAdminSlides() async {
    final rows = await ApiService.getSliders('login');
    if (!mounted || rows.isEmpty) return;
    final slides = <_Slide>[
      for (var i = 0; i < rows.length; i++)
        _Slide(
          title: (rows[i]['title'] as String?)?.trim() ?? '',
          subtitle: (rows[i]['subtitle'] as String?)?.trim(),
          bgColor: _builtIn[i % _builtIn.length].bgColor,
          imageUrl: rows[i]['image_url'] as String?,
          // A slide whose image fails to load shows a built-in photo instead.
          assetPath: _builtIn[i % _builtIn.length].assetPath,
          fit: _fitFor(rows[i]['fit_mode'] as String?),
          alignment: _alignmentFor(rows[i]['crop_position'] as String?),
        ),
    ];
    setState(() => _slides = slides);
    _startAutoSlide();
  }

  // fit_mode: crop → fill the area (cut the edges); fit / contain → whole image.
  static BoxFit _fitFor(String? mode) => switch ((mode ?? '').toLowerCase()) {
        'fit' || 'contain' => BoxFit.contain,
        'stretch' || 'fill' => BoxFit.fill,
        _ => BoxFit.cover,
      };

  // crop_position: which part stays visible when the image is cropped.
  static Alignment _alignmentFor(String? pos) => switch ((pos ?? '').toLowerCase()) {
        'top' => Alignment.topCenter,
        'bottom' => Alignment.bottomCenter,
        'left' => Alignment.centerLeft,
        'right' => Alignment.centerRight,
        _ => Alignment.center,
      };

  // Every 3 s to the next slide. Not with a single slide, and paused while a
  // finger is on the slider (restarted when it lifts).
  void _startAutoSlide() {
    _autoSlideTimer?.cancel();
    if (_slides.length < 2) return;
    _autoSlideTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted || !_pageController.hasClients) return;
      _pageController.nextPage(
        duration: const Duration(milliseconds: 450),
        curve: Curves.easeInOut,
      );
    });
  }

  @override
  void dispose() {
    _autoSlideTimer?.cancel();
    _pageController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final screenH = MediaQuery.of(context).size.height;
    final onboardH = screenH * 0.35;
    final keyboardH = MediaQuery.of(context).viewInsets.bottom;
    final keyboardOpen = keyboardH > 0;

    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: SafeArea(
        bottom: false,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 400),
          color: _currentBg,
          child: Stack(
            children: [
              // ── Slides — slide off-screen upward when keyboard opens
              AnimatedPositioned(
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeInOut,
                top: keyboardOpen ? -onboardH : 0,
                left: 0, right: 0,
                height: onboardH + curveDepth,
                child: Listener(
                  onPointerDown: (_) => _autoSlideTimer?.cancel(),
                  onPointerUp: (_) => _startAutoSlide(),
                  onPointerCancel: (_) => _startAutoSlide(),
                  child: PageView.builder(
                    controller: _pageController,
                    // One slide: no swiping, no endless loop.
                    itemCount: _slides.length < 2 ? 1 : null,
                    onPageChanged: (i) => setState(() => _page = i),
                    itemBuilder: (_, i) => _SlidePage(slide: _slides[i % _slides.length]),
                  ),
                ),
              ),

              // ── Login panel — expands to fill screen when keyboard opens
              AnimatedPositioned(
                duration: const Duration(milliseconds: 320),
                curve: Curves.easeInOut,
                top: keyboardOpen ? 0 : onboardH,
                left: 0, right: 0,
                bottom: keyboardH,
                child: const LoginScreen(),
              ),

              // ── Dots — one per slide; hidden with one slide or the keyboard open
              if (_slides.length > 1)
                AnimatedPositioned(
                  duration: const Duration(milliseconds: 220),
                  curve: Curves.easeInOut,
                  top: keyboardOpen ? -20 : onboardH - 10,
                  left: 0, right: 0,
                  child: AnimatedOpacity(
                    opacity: keyboardOpen ? 0.0 : 1.0,
                    duration: const Duration(milliseconds: 150),
                    child: Center(
                      child: AnimatedSmoothIndicator(
                        activeIndex: _index,
                        count: _slides.length,
                        effect: const ExpandingDotsEffect(
                          dotHeight: 6,
                          dotWidth: 6,
                          expansionFactor: 3,
                          spacing: 5,
                          activeDotColor: AppColors.brandGreen,
                          dotColor: Color(0x442A9D5C),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

// ─────────────────────────────────────────────────────────────────────────────
// One slide: a built-in photo, or an admin slide (image from our server, with
// the built-in photo as its fallback).
// ─────────────────────────────────────────────────────────────────────────────

class _Slide {
  final String title;
  final String? subtitle;
  final Color bgColor;
  final String? imageUrl;    // admin slide
  final String assetPath;    // built-in photo, or the admin slide's fallback
  final BoxFit fit;
  final Alignment alignment;

  const _Slide({
    required this.title,
    this.subtitle,
    required this.bgColor,
    this.imageUrl,
    required this.assetPath,
    this.fit = BoxFit.cover,
    this.alignment = Alignment.center,
  });
}

class _SlidePage extends StatelessWidget {
  final _Slide slide;
  const _SlidePage({required this.slide});

  @override
  Widget build(BuildContext context) {
    final asset = Image.asset(slide.assetPath, fit: BoxFit.cover, alignment: Alignment.center);
    final hasTitle = slide.title.isNotEmpty;
    final hasSubtitle = (slide.subtitle ?? '').isNotEmpty;

    return Stack(
      fit: StackFit.expand,
      children: [
        // Full-bleed photo — fills the whole slide area, including the extra
        // curveDepth strip at the bottom that shows through the login panel's
        // U-curve cutout (see _UCurveClipper in login_screen.dart).
        if (slide.imageUrl == null)
          asset
        else
          Image.network(
            slide.imageUrl!,
            fit: slide.fit,
            alignment: slide.alignment,
            // While loading: the slide's soft background colour.
            loadingBuilder: (_, child, progress) =>
                progress == null ? child : ColoredBox(color: slide.bgColor),
            errorBuilder: (_, __, ___) => asset,
          ),
        // Bottom scrim so the text stays readable over any photo content.
        if (hasTitle || hasSubtitle)
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.transparent, Colors.black38],
                stops: [0.4, 1.0],
              ),
            ),
          ),
        if (hasTitle || hasSubtitle)
          Positioned(
            left: 24,
            right: 24,
            // Just above the curve's bulge so the text is never clipped by
            // the login panel dipping up into the center.
            bottom: _OnboardingScreenState.curveDepth + 18,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (hasTitle)
                  Text(
                    slide.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                      color: Colors.white,
                      height: 1.25,
                      letterSpacing: -0.2,
                      shadows: [Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 1))],
                    ),
                  ),
                if (hasSubtitle) ...[
                  const SizedBox(height: 4),
                  Text(
                    slide.subtitle!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12.5,
                      color: Colors.white,
                      height: 1.3,
                      shadows: [Shadow(color: Colors.black54, blurRadius: 6, offset: Offset(0, 1))],
                    ),
                  ),
                ],
              ],
            ),
          ),
      ],
    );
  }
}
