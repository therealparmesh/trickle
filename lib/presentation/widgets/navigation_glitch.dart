import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

/// Carries the root route's visibility across the shell's nested Navigator.
final class NavigationGlitchScope extends InheritedWidget {
  const NavigationGlitchScope({
    required this.route,
    required this.isCurrent,
    required super.child,
    super.key,
  });

  final ModalRoute<dynamic>? route;
  final bool isCurrent;

  @override
  bool updateShouldNotify(NavigationGlitchScope oldWidget) =>
      route != oldWidget.route || isCurrent != oldWidget.isCurrent;
}

/// A brief, non-interactive signal effect for route navigation.
///
/// The live route stays mounted beneath a temporary glitched snapshot, so the
/// effect cannot reset page state, duplicate work, or intercept input.
final class NavigationGlitch extends StatefulWidget {
  const NavigationGlitch({required this.child, this.random, super.key});

  static const duration = Duration(milliseconds: 190);

  final Widget child;
  @visibleForTesting
  final math.Random? random;

  @override
  State<NavigationGlitch> createState() => _NavigationGlitchState();
}

class _NavigationGlitchState extends State<NavigationGlitch>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  // The shader intentionally distorts the snapshot, so more resolution only
  // increases transient texture memory without improving the visible effect.
  static const _maxCapturePixelRatio = 1.5;
  static const _shaderAsset = 'packages/animated_glitch/shader/glitch.frag';

  final _snapshot = SnapshotController();
  late final _painter = _GlitchPainter(_animation);
  late final _random = widget.random ?? math.Random();
  late final _animation = AnimationController(
    vsync: this,
    duration: NavigationGlitch.duration,
  )..addStatusListener(_handleAnimationStatus);
  bool _visible = false;
  bool _pending = false;
  bool _starting = false;
  ModalRoute<dynamic>? _route;
  ModalRoute<dynamic>? _shellRoute;

  bool get _canCapture =>
      _visible &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      _isSettled(_route) &&
      _isSettled(_shellRoute);

  bool _isSettled(ModalRoute<dynamic>? route) =>
      route?.isCurrent != false &&
      route?.animation?.isAnimating != true &&
      route?.secondaryAnimation?.isAnimating != true;

  bool get _reduceMotion =>
      MediaQuery.disableAnimationsOf(context) ||
      View.of(context).platformDispatcher.accessibilityFeatures.reduceMotion;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAccessibilityFeatures() {
    if (_reduceMotion) _cancelEffect();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_scheduleCapture());
    } else {
      _cancelEffect(keepPending: true);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final shell = context
        .dependOnInheritedWidgetOfExactType<NavigationGlitchScope>();
    final route = ModalRoute.of(context);
    if (_route != route || _shellRoute != shell?.route) {
      _listenToRoutes(add: false);
      _route = route;
      _shellRoute = shell?.route;
      _listenToRoutes(add: true);
    }
    final wasVisible = _visible;
    _visible =
        ModalRoute.isCurrentOf(context) != false && shell?.isCurrent != false;
    if (!_visible || _reduceMotion) {
      _cancelEffect();
      return;
    }
    if (!wasVisible) {
      // Choose once on arrival, not again while waiting for the final frame.
      _pending = _random.nextInt(4) == 0;
    }
    unawaited(_scheduleCapture());
  }

  void _listenToRoutes({required bool add}) {
    for (final route in [_route, _shellRoute]) {
      for (final animation in [route?.animation, route?.secondaryAnimation]) {
        if (add) {
          animation?.addStatusListener(_handleRouteAnimationStatus);
        } else {
          animation?.removeStatusListener(_handleRouteAnimationStatus);
        }
      }
    }
  }

  void _handleRouteAnimationStatus(AnimationStatus status) {
    unawaited(_scheduleCapture());
  }

  Future<void> _scheduleCapture() async {
    if (!mounted ||
        !_pending ||
        !_canCapture ||
        _starting ||
        _snapshot.allowSnapshotting) {
      return;
    }
    _starting = true;
    try {
      if (_painter.shader == null) {
        final program = await ui.FragmentProgram.fromAsset(_shaderAsset);
        if (!mounted) return;
        _painter.shader = program.fragmentShader();
      }
      // The nested and root routes must both have painted their final layout.
      WidgetsBinding.instance.ensureVisualUpdate();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !_pending || !_canCapture) return;
      _snapshot.allowSnapshotting = true;
      unawaited(_animation.forward(from: 0));
    } on Object {
      if (mounted) _cancelEffect();
    } finally {
      _starting = false;
    }
  }

  void _handleAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.completed) _cancelEffect();
  }

  void _cancelEffect({bool keepPending = false}) {
    if (!keepPending) _pending = false;
    _snapshot.allowSnapshotting = false;
    _animation.reset();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _listenToRoutes(add: false);
    _painter.dispose();
    _snapshot.dispose();
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final media = MediaQuery.of(context);
    return MediaQuery(
      data: media.copyWith(
        devicePixelRatio: math.min(
          media.devicePixelRatio,
          _maxCapturePixelRatio,
        ),
      ),
      child: SnapshotWidget(
        controller: _snapshot,
        mode: SnapshotMode.permissive,
        autoresize: true,
        painter: _painter,
        child: MediaQuery(data: media, child: widget.child),
      ),
    );
  }
}

final class _GlitchPainter extends SnapshotPainter {
  _GlitchPainter(this.animation) {
    animation.addListener(notifyListeners);
  }

  static const _distortionLevel = 0.018;
  static const _colorChannelLevel = 0.006;
  static const _glitchChance = 100.0;
  static const _glitchSlices = 4.0;

  ui.FragmentShader? shader;
  final Animation<double> animation;

  @override
  void paint(
    PaintingContext context,
    Offset offset,
    Size size,
    PaintingContextCallback painter,
  ) => painter(context, offset);

  @override
  void paintSnapshot(
    PaintingContext context,
    Offset offset,
    Size size,
    ui.Image image,
    Size sourceSize,
    double pixelRatio,
  ) {
    final effect = shader!;
    final canvas = context.canvas;
    final elapsedSeconds =
        animation.value *
        NavigationGlitch.duration.inMicroseconds /
        Duration.microsecondsPerSecond;
    effect
      ..setFloat(0, elapsedSeconds)
      ..setFloat(1, size.width)
      ..setFloat(2, size.height)
      ..setFloat(3, _distortionLevel)
      ..setFloat(4, _colorChannelLevel)
      ..setFloat(5, 1)
      ..setFloat(6, _glitchChance)
      ..setFloat(7, 1)
      ..setFloat(8, 1)
      ..setFloat(9, 0)
      ..setFloat(10, 1)
      ..setFloat(11, _glitchSlices)
      ..setImageSampler(0, image, filterQuality: FilterQuality.medium);

    canvas.save();
    canvas.translate(offset.dx, offset.dy);
    canvas.drawRect(Offset.zero & size, Paint()..shader = effect);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _GlitchPainter oldDelegate) =>
      oldDelegate != this;

  @override
  void dispose() {
    animation.removeListener(notifyListeners);
    shader?.dispose();
    super.dispose();
  }
}
