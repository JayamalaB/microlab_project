import 'dart:async';

import 'package:flutter/material.dart';

import 'app_messages.dart';

// Shared rules for reloading data on screen (pull, return to the app, live
// event, timer):
//
//  1. A screen that already shows data is never blanked: the full-screen
//     spinner is for the very first load only (KeepDataRefresh.fullLoading).
//  2. A failed reload keeps the data and shows a short message; the full
//     error screen with Retry is only for when there is nothing to show yet
//     (KeepDataRefresh.run). The message is shown once per run of failures,
//     so a 60-second timer while offline does not repeat it every minute.
//  3. Coming back to the app reloads only after 30 seconds or more away
//     (ResumeReloadGate).
//
//   final _refresh = KeepDataRefresh();
//   final _resume  = ResumeReloadGate();
//
//   Future<void> _load() async {
//     if (!_loaded) setState(() => _loading = true);   // first load only
//     await _refresh.run(
//       context: context,
//       hasData: _loaded,
//       load: () async { final rows = await api(); setState(() => _rows = rows); },
//       onEmptyError: (e) => setState(() => _error = '…'),
//     );
//     _loaded = _loaded || _refresh.lastOk;
//   }
//
//   void didChangeAppLifecycleState(AppLifecycleState s) {
//     if (_resume.shouldReload(s)) _load();
//   }

class KeepDataRefresh {
  KeepDataRefresh();

  static const String failMessage = "Couldn't refresh. Check your internet and try again.";

  /// True when the full-screen spinner may show: only before anything has
  /// been shown.
  static bool fullLoading({required bool hasData}) => !hasData;

  bool _noticeShown = false;
  bool _lastOk = false;

  /// Whether the last [run] succeeded.
  bool get lastOk => _lastOk;

  /// Runs [load]; a throw is a failure (see [RefreshFailed] for a failed
  /// request that did not throw by itself):
  ///  - with data on screen ([hasData]): the data stays and [failMessage] is
  ///    shown (once until the next success);
  ///  - with nothing on screen: [onEmptyError] is called, for the full error
  ///    screen.
  /// Returns whether it succeeded.
  Future<bool> run({
    required BuildContext context,
    required bool hasData,
    required Future<void> Function() load,
    void Function(Object error)? onEmptyError,
  }) async {
    Object? error;
    try {
      await load();
    } catch (e) {
      error = e;
    }
    if (error == null) {
      _lastOk = true;
      _noticeShown = false;
      return true;
    }
    _lastOk = false;
    if (!context.mounted) return false;
    if (hasData) {
      if (!_noticeShown) {
        _noticeShown = true;
        AppMessages.error(context, failMessage);
      }
    } else {
      onEmptyError?.call(error);
    }
    return false;
  }
}

/// Thrown inside a [KeepDataRefresh.run] load when a request failed without
/// throwing by itself (e.g. an API helper that returns null or a non-200).
class RefreshFailed implements Exception {
  const RefreshFailed([this.reason = 'request failed']);
  final String reason;
  @override
  String toString() => 'RefreshFailed: $reason';
}

/// Runs one reload at a time for a screen that is asked to reload from many
/// places (pull, live events, return to the app).
///
/// A request made while a reload is running is not dropped, because the reply
/// on its way may be older than the event that asked: one more reload runs
/// after the current one, however many requests came in. As reloads never
/// overlap, an older reply can't overwrite a newer one.
///
/// [_load] must end by itself (the API calls have timeouts), or later
/// requests would keep waiting.
class RefreshQueue {
  RefreshQueue(this._load);

  final Future<void> Function() _load;
  bool _running = false;
  Completer<void>? _followUp;

  /// Completes when a reload that started at or after this call has ended.
  Future<void> request() async {
    if (_running) return (_followUp ??= Completer<void>()).future;
    _running = true;
    try {
      await _load();
    } finally {
      _running = false;
      final next = _followUp;
      _followUp = null;
      if (next != null) next.complete(request());
    }
  }
}

/// Decides whether coming back to the app should reload: only after
/// [minAway] (30 s) or more in the background.
class ResumeReloadGate {
  ResumeReloadGate({this.minAway = const Duration(seconds: 30), DateTime Function()? clock})
      : _clock = clock ?? DateTime.now;

  final Duration minAway;
  final DateTime Function() _clock;
  DateTime? _leftAt;

  /// Feed every lifecycle change; true when this one is a return after
  /// [minAway] or more.
  bool shouldReload(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.inactive:
        _leftAt ??= _clock();
        return false;
      case AppLifecycleState.resumed:
        final left = _leftAt;
        _leftAt = null;
        return left != null && _clock().difference(left) >= minAway;
      case AppLifecycleState.detached:
        return false;
    }
  }
}

/// Pull-to-refresh that also works on an empty or short screen: [child] that
/// is not a scroll view (an empty state, a column) is made pullable by
/// stretching it to the screen height inside an always-scrollable view.
/// Pass [scrollable] true when [child] is already a vertical scroll view.
class PullToRefresh extends StatelessWidget {
  const PullToRefresh({super.key, required this.onRefresh, required this.child, this.scrollable = false, this.color});

  final Future<void> Function() onRefresh;
  final Widget child;
  final bool scrollable;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      onRefresh: onRefresh,
      color: color,
      child: scrollable
          ? child
          : LayoutBuilder(
              builder: (_, box) => SingleChildScrollView(
                physics: const AlwaysScrollableScrollPhysics(),
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: box.maxHeight),
                  child: child,
                ),
              ),
            ),
    );
  }
}
