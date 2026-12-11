import 'dart:convert';

final class WebVideoEvent {
  const WebVideoEvent({
    required this.state,
    required this.sourceUri,
    required this.observerToken,
    required this.revision,
    required this.playing,
    required this.buffering,
    required this.backgrounded,
    required this.controlRevision,
  });

  static WebVideoEvent? decode(String message) {
    try {
      final value = jsonDecode(message);
      if (value is! Map) return null;
      final state = value['state'];
      final url = value['url'];
      final observerToken = value['observerToken'];
      final revision = value['revision'];
      if (state is! String ||
          url is! String ||
          observerToken is! int ||
          revision is! int) {
        return null;
      }
      final sourceUri = Uri.tryParse(url);
      if (sourceUri == null) return null;
      final playing = value['playing'];
      final buffering = value['buffering'];
      final controlRevision = value['controlRevision'];
      if ((state == 'video-state' || state == 'pip-resume-result') &&
          (playing is! bool || buffering is! bool)) {
        return null;
      }
      return WebVideoEvent(
        state: state,
        sourceUri: sourceUri,
        observerToken: observerToken,
        revision: revision,
        playing: playing == true,
        buffering: buffering == true,
        backgrounded: value['backgrounded'] == true,
        controlRevision: controlRevision is int ? controlRevision : null,
      );
    } on FormatException {
      return null;
    }
  }

  final String state;
  final Uri sourceUri;
  final int observerToken;
  final int revision;
  final bool playing;
  final bool buffering;
  final bool backgrounded;
  final int? controlRevision;
}

String webVideoObserverScript(int observerToken) =>
    '''
(() => {
  const observerToken = $observerToken;
  if (window.__trickleVideoObserverToken === observerToken) {
    if (typeof window.__trickleVideoReportState === 'function') {
      window.__trickleVideoReportState();
    }
    return;
  }
  if (typeof window.__trickleVideoObserverCleanup === 'function') {
    window.__trickleVideoObserverCleanup();
  }
  window.__trickleVideoObserverToken = observerToken;

  let revision = 0;
  let lastPlaybackSignature = null;
  const cleanups = [];
  const send = (state, details = {}) => {
    if (window.__trickleVideoObserverToken !== observerToken) return;
    try {
      window.TrickleVideoState.postMessage(JSON.stringify(Object.assign({
        state: state,
        url: window.location.href,
        observerToken: observerToken,
        revision: ++revision,
        backgrounded: document.visibilityState === 'hidden',
      }, details)));
    } catch (_) {}
  };
  const mode = (video) => {
    if (video.webkitPresentationMode) return video.webkitPresentationMode;
    return document.pictureInPictureElement === video
        ? 'picture-in-picture'
        : 'inline';
  };
  const area = (video) => {
    const rect = video.getBoundingClientRect();
    return Math.max(0, rect.width) * Math.max(0, rect.height);
  };
  const selectVideo = () => {
    const videos = Array.from(document.querySelectorAll('video'))
        .filter((video) => video.isConnected);
    if (videos.length === 0) return null;
    const pictureInPicture = videos.find(
      (video) => mode(video) === 'picture-in-picture'
    );
    if (pictureInPicture) return pictureInPicture;
    const playing = videos.filter((video) => !video.paused && !video.ended);
    const candidates = playing.length > 0
        ? playing
        : videos.filter((video) => !video.ended);
    const pool = candidates.length > 0 ? candidates : videos;
    return pool.reduce(
      (selected, video) => area(video) > area(selected) ? video : selected
    );
  };
  const playbackDetails = (video, buffering = false) => {
    const playing = !video.paused && !video.ended;
    return {
      playing: playing,
      buffering: playing && buffering,
    };
  };
  const reportState = (buffering = false, force = false) => {
    const video = selectVideo();
    if (!video) return;
    const details = playbackDetails(video, buffering);
    const signature = details.playing + ':' + details.buffering;
    if (!force && signature === lastPlaybackSignature) return;
    lastPlaybackSignature = signature;
    send('video-state', details);
  };
  window.__trickleVideoReportState = reportState;

  const observe = (video) => {
    if (video.__trickleObservedToken === observerToken) return;
    video.__trickleObservedToken = observerToken;
    video.setAttribute('playsinline', '');
    video.setAttribute('webkit-playsinline', '');
    let inPictureInPicture = false;

    const listen = (event, callback) => {
      video.addEventListener(event, callback);
      cleanups.push(() => video.removeEventListener(event, callback));
    };

    const updatePresentation = () => {
      const active = mode(video) === 'picture-in-picture';
      if (active === inPictureInPicture) return;
      inPictureInPicture = active;
      if (active) {
        send('pip-start');
        reportState();
      } else if (video.paused) {
        send('pip-dismissed');
      } else {
        send('pip-restored');
        reportState();
      }
    };
    listen('webkitpresentationmodechanged', updatePresentation);
    listen('enterpictureinpicture', updatePresentation);
    listen('leavepictureinpicture', updatePresentation);
    listen('play', () => reportState(true));
    listen('playing', () => reportState());
    listen('pause', () => reportState());
    listen('waiting', () => reportState(true));
    listen('stalled', () => reportState(true));
    listen('seeking', () => reportState(true));
    listen('canplay', () => reportState());
    listen('seeked', () => reportState());
    listen('timeupdate', () => reportState());
    listen('ended', () => reportState());
    listen('emptied', () => reportState());
    listen('error', () => {
      if (selectVideo() === video) send('video-error');
    });
    reportState();
  };
  const command = (video, action, controlRevision) => {
    if (action === 'play' || action === 'resume-after-picture-in-picture') {
      const report = action === 'play'
        ? () => reportState(false, true)
        : () => send('pip-resume-result', {
            ...playbackDetails(video), controlRevision,
          });
      try {
        const result = video.play();
        if (result && typeof result.then === 'function') {
          result.then(report, report);
        } else {
          setTimeout(report, 0);
        }
      } catch (_) {
        report();
      }
      return;
    }
    if (action === 'picture-in-picture') {
      let webKitSupport = null;
      if (typeof video.webkitSupportsPresentationMode === 'function') {
        try {
          webKitSupport = video.webkitSupportsPresentationMode(
            'picture-in-picture'
          );
        } catch (_) {
          webKitSupport = false;
        }
      }
      if (webKitSupport === true &&
          typeof video.webkitSetPresentationMode === 'function') {
        try {
          video.webkitSetPresentationMode('picture-in-picture');
        } catch (_) {
          send('pip-request-failed');
        }
        return;
      }
      if (webKitSupport === false) {
        send('pip-request-failed');
        return;
      }
      if (typeof video.requestPictureInPicture === 'function') {
        try {
          video.requestPictureInPicture().then(
            () => send('pip-request-succeeded'),
            () => send('pip-request-failed'),
          );
        } catch (_) {
          send('pip-request-failed');
        }
        return;
      }
      send('pip-request-failed');
    }
  };
  const dispatchCommand = (action, controlRevision) => {
    if (action === 'pause') {
      document.querySelectorAll('video').forEach((video) => video.pause());
      setTimeout(() => reportState(), 0);
      return;
    }
    const video = selectVideo();
    if (!video) {
      if (action === 'resume-after-picture-in-picture') {
        send('pip-resume-result', {
          playing: false,
          buffering: false,
          controlRevision,
        });
      } else if (action === 'play') {
        send('video-state', {playing: false, buffering: false});
      } else if (action === 'picture-in-picture-status') {
        send('pip-dismissed');
      } else if (action === 'picture-in-picture') {
        send('pip-request-failed');
      }
      return;
    }
    if (action === 'picture-in-picture-status') {
      const active = mode(video) === 'picture-in-picture';
      send(active ? 'pip-active' : (
        video.paused ? 'pip-dismissed' : 'pip-restored'
      ));
      return;
    }
    command(video, action, controlRevision);
    if (action === 'play' || action === 'resume-after-picture-in-picture') return;
    setTimeout(() => reportState(), 0);
    setTimeout(() => reportState(), 250);
  };
  const receiveCommand = (event) => {
    const action = event.data && event.data.__trickleVideoCommand;
    if (action === 'play' || action === 'pause' ||
        action === 'picture-in-picture' ||
        action === 'resume-after-picture-in-picture' ||
        action === 'picture-in-picture-status') {
      dispatchCommand(action, event.data.controlRevision);
    }
  };
  window.addEventListener('message', receiveCommand);
  cleanups.push(() => window.removeEventListener('message', receiveCommand));
  const scan = (root) => {
    if (root instanceof HTMLVideoElement) observe(root);
    if (root.querySelectorAll) root.querySelectorAll('video').forEach(observe);
  };
  scan(document);
  const mutationObserver = new MutationObserver((changes) => {
    changes.forEach((change) => change.addedNodes.forEach(scan));
  });
  mutationObserver.observe(document, {childList: true, subtree: true});
  window.__trickleVideoObserverCleanup = () => {
    mutationObserver.disconnect();
    cleanups.splice(0).forEach((cleanup) => cleanup());
  };
  reportState();
})();
''';
