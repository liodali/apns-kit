/// Builders for APNs notification payloads.
library;

import 'dart:convert';

/// The importance and delivery timing of a notification.
enum InterruptionLevel {
  passive('passive'),
  active('active'),
  timeSensitive('time-sensitive'),
  critical('critical');

  final String headerValue;

  const InterruptionLevel(this.headerValue);
}

/// Whether a payload starts, updates or ends a Live Activity.
enum LiveActivityEvent {
  start('start'),
  update('update'),
  end('end');

  final String headerValue;

  const LiveActivityEvent(this.headerValue);
}

int _epochSeconds(DateTime date) => date.millisecondsSinceEpoch ~/ 1000;

Map<String, Object?> _localizedText(String locKey, List<String>? locArgs) => {
      'loc-key': locKey,
      if (locArgs != null && locArgs.isNotEmpty) 'loc-args': List.of(locArgs),
    };

/// Recursively snapshots JSON-like collections so a caller mutating the original
/// data after passing it cannot change the payload (M5). Primitives are returned
/// as-is; maps and lists are copied including nested collections.
Object? _snapshotValue(Object? value) {
  if (value is Map) {
    return {
      for (final entry in value.entries) '${entry.key}': _snapshotValue(entry.value),
    };
  }
  if (value is List) {
    return value.map(_snapshotValue).toList();
  }
  return value;
}

Map<String, Object?>? _snapshotMap(Map<String, Object?>? map) => map == null
    ? null
    : {for (final entry in map.entries) entry.key: _snapshotValue(entry.value)};

/// Builds APNs notification payloads: the `aps` dictionary with Apple's keys,
/// plus custom top-level properties.
///
/// This is the general-purpose, low-level escape hatch (M7): it can express most
/// payloads but does not enforce every Live Activity rule. For Live Activities,
/// prefer [LiveActivityPayloadBuilder], the safe, discoverable path that validates
/// Apple's start/update/end rules at build time. Both share the same internal
/// serialization helpers so their wire output stays consistent.
///
/// Setting a Live Activity [setEvent] makes this a Live Activity payload: the
/// sound moves into the alert, and localized titles and bodies are written as
/// `{"loc-key", "loc-args"}` objects, as ActivityKit expects.
class ApnsPayloadBuilder {
  static const _apsKey = 'aps';

  /// The name of the default system sound.
  static const defaultSoundFilename = 'default';

  bool _preferStringRepresentationForAlerts = false;
  String? _alertBody;
  String? _localizedAlertKey;
  List<String>? _localizedAlertArguments;
  String? _alertTitle;
  String? _localizedAlertTitleKey;
  List<String>? _localizedAlertTitleArguments;
  String? _alertSubtitle;
  String? _localizedAlertSubtitleKey;
  List<String>? _localizedAlertSubtitleArguments;
  String? _launchImageFileName;
  bool _showActionButton = true;
  String? _actionButtonLabel;
  String? _localizedActionButtonKey;
  int? _badgeNumber;
  String? _categoryName;
  String? _soundFileName;
  ({int critical, String name, double volume})? _soundForCriticalAlert;
  bool _contentAvailable = false;
  bool _mutableContent = false;
  String? _threadId;
  String? _targetContentId;
  String? _summaryArgument;
  int? _summaryArgumentCount;
  InterruptionLevel? _interruptionLevel;
  double? _relevanceScore;
  String? _filterCriteria;
  List<String>? _urlArguments;
  String? _attributesType;
  Map<String, Object?>? _attributes;
  Map<String, Object?>? _contentState;
  bool _inputPushToken = false;
  String? _inputPushChannel;
  LiveActivityEvent? _event;
  DateTime? _timestamp;
  DateTime? _dismissalDate;
  DateTime? _staleDate;
  final Map<String, Object?> _customProperties = {};

  /// When the alert has only a body, write `aps.alert` as a plain string
  /// instead of a dictionary.
  ApnsPayloadBuilder setPreferStringRepresentationForAlerts(bool prefer) {
    _preferStringRepresentationForAlerts = prefer;
    return this;
  }

  ApnsPayloadBuilder setAlertBody(String? alertBody) {
    _alertBody = alertBody;
    return this;
  }

  ApnsPayloadBuilder setLocalizedAlertMessage(String? localizedAlertKey,
      [List<String> alertArguments = const []]) {
    _localizedAlertKey = localizedAlertKey;
    _localizedAlertArguments = List.of(alertArguments);
    return this;
  }

  ApnsPayloadBuilder setAlertTitle(String? alertTitle) {
    _alertTitle = alertTitle;
    return this;
  }

  ApnsPayloadBuilder setLocalizedAlertTitle(String? localizedAlertTitleKey,
      [List<String> alertTitleArguments = const []]) {
    _localizedAlertTitleKey = localizedAlertTitleKey;
    _localizedAlertTitleArguments = List.of(alertTitleArguments);
    return this;
  }

  ApnsPayloadBuilder setAlertSubtitle(String? alertSubtitle) {
    _alertSubtitle = alertSubtitle;
    return this;
  }

  ApnsPayloadBuilder setLocalizedAlertSubtitle(String? localizedAlertSubtitleKey,
      [List<String> alertSubtitleArguments = const []]) {
    _localizedAlertSubtitleKey = localizedAlertSubtitleKey;
    _localizedAlertSubtitleArguments = List.of(alertSubtitleArguments);
    return this;
  }

  ApnsPayloadBuilder setLaunchImageFileName(String? launchImageFileName) {
    _launchImageFileName = launchImageFileName;
    return this;
  }

  ApnsPayloadBuilder setShowActionButton(bool showActionButton) {
    _showActionButton = showActionButton;
    return this;
  }

  ApnsPayloadBuilder setActionButtonLabel(String? action) {
    _actionButtonLabel = action;
    return this;
  }

  ApnsPayloadBuilder setLocalizedActionButtonKey(String? localizedActionButtonKey) {
    _localizedActionButtonKey = localizedActionButtonKey;
    return this;
  }

  ApnsPayloadBuilder setBadgeNumber(int? badgeNumber) {
    _badgeNumber = badgeNumber;
    return this;
  }

  ApnsPayloadBuilder setCategoryName(String? categoryName) {
    _categoryName = categoryName;
    return this;
  }

  /// Sets the sound to play, by file name in the app bundle; use
  /// [defaultSoundFilename] for the system sound.
  ApnsPayloadBuilder setSound(String? soundFileName) {
    _soundFileName = soundFileName;
    _soundForCriticalAlert = null;
    return this;
  }

  /// Sets the sound for a critical alert, at a [soundVolume] between 0 and 1
  /// inclusive. Requires the critical alerts entitlement.
  ApnsPayloadBuilder setCriticalAlertSound(
      String soundFileName, bool isCriticalAlert, double soundVolume) {
    if (soundVolume < 0 || soundVolume > 1) {
      throw RangeError.range(soundVolume, 0, 1, 'soundVolume');
    }
    _soundFileName = null;
    _soundForCriticalAlert = (
      critical: isCriticalAlert ? 1 : 0,
      name: soundFileName,
      volume: soundVolume,
    );
    return this;
  }

  ApnsPayloadBuilder setContentAvailable(bool contentAvailable) {
    _contentAvailable = contentAvailable;
    return this;
  }

  ApnsPayloadBuilder setMutableContent(bool mutableContent) {
    _mutableContent = mutableContent;
    return this;
  }

  ApnsPayloadBuilder setThreadId(String? threadId) {
    _threadId = threadId;
    return this;
  }

  ApnsPayloadBuilder setTargetContentId(String? targetContentId) {
    _targetContentId = targetContentId;
    return this;
  }

  ApnsPayloadBuilder setSummaryArgument(String? summaryArgument) {
    _summaryArgument = summaryArgument;
    return this;
  }

  ApnsPayloadBuilder setSummaryArgumentCount(int? summaryArgumentCount) {
    _summaryArgumentCount = summaryArgumentCount;
    return this;
  }

  ApnsPayloadBuilder setInterruptionLevel(InterruptionLevel? interruptionLevel) {
    _interruptionLevel = interruptionLevel;
    return this;
  }

  ApnsPayloadBuilder setRelevanceScore(double? relevanceScore) {
    if (relevanceScore != null && relevanceScore.isNaN) {
      throw ArgumentError.value(relevanceScore, 'relevanceScore', 'Must be a number');
    }
    _relevanceScore = relevanceScore;
    return this;
  }

  /// Sets the `filter-criteria` key: criteria the system evaluates to determine
  /// whether it displays the notification in the person's current Focus.
  ///
  /// See https://developer.apple.com/documentation/appintents/setfocusfilterintent
  ApnsPayloadBuilder setFilterCriteria(String? filterCriteria) {
    _filterCriteria = filterCriteria;
    return this;
  }

  /// Sets URL arguments for Safari/web push notifications (`url-args`).
  ApnsPayloadBuilder setUrlArguments(List<String>? urlArguments) {
    _urlArguments = urlArguments == null ? null : List.of(urlArguments);
    return this;
  }

  /// Adds a custom, top-level property to the payload, outside `aps`.
  ///
  /// Throws [ArgumentError] if [key] is `aps`, which is reserved.
  ApnsPayloadBuilder addCustomProperty(String key, Object? value) {
    if (key == _apsKey) {
      throw ArgumentError.value(key, 'key', 'Custom property key must not be aps');
    }
    // Snapshot so later caller mutation cannot change the payload (M5).
    _customProperties[key] = _snapshotValue(value);
    return this;
  }

  /// Sets the type of the Live Activity attributes for push-to-start Live
  /// Activities.
  ApnsPayloadBuilder setAttributesType(String? attributesType) {
    _attributesType = attributesType;
    return this;
  }

  /// Sets the attributes of a push-to-start Live Activity.
  ApnsPayloadBuilder setAttributes(Map<String, Object?>? attributes) {
    _attributes = _snapshotMap(attributes);
    return this;
  }

  /// Sets the content state of a Live Activity.
  ApnsPayloadBuilder setContentState(Map<String, Object?>? contentState) {
    _contentState = _snapshotMap(contentState);
    return this;
  }

  /// For Live Activity `start` events (iOS 18+): asks the system to create an
  /// update push token for the new Live Activity (`"input-push-token": 1`).
  ApnsPayloadBuilder setInputPushToken(bool inputPushToken) {
    _inputPushToken = inputPushToken;
    return this;
  }

  /// For Live Activity `start` events (iOS 18+): subscribes the new Live
  /// Activity to a broadcast channel (`"input-push-channel"`).
  ApnsPayloadBuilder setInputPushChannel(String? channelId) {
    _inputPushChannel = channelId;
    return this;
  }

  /// Sets the Live Activity event; see the class docs for what changes.
  ApnsPayloadBuilder setEvent(LiveActivityEvent? event) {
    _event = event;
    return this;
  }

  /// Sets the time at which a Live Activity update was generated.
  ApnsPayloadBuilder setTimestamp(DateTime? timestamp) {
    _timestamp = timestamp;
    return this;
  }

  /// Sets the time at which an ended Live Activity is removed from the Lock
  /// Screen.
  ApnsPayloadBuilder setDismissalDate(DateTime? dismissalDate) {
    _dismissalDate = dismissalDate;
    return this;
  }

  /// Sets the time at which a Live Activity becomes stale.
  ApnsPayloadBuilder setStaleDate(DateTime? staleDate) {
    _staleDate = staleDate;
    return this;
  }

  /// Builds the payload as a JSON string.
  String build() => jsonEncode(buildPayloadMap());

  /// Builds an MDM payload with the given push magic value; all other
  /// properties are ignored.
  String buildMdmPayload(String pushMagicValue) =>
      jsonEncode({'mdm': pushMagicValue});

  /// Builds the payload as a map (before JSON serialization).
  Map<String, Object?> buildPayloadMap() {
    final isLiveActivityPayload = _event != null;
    final aps = <String, Object?>{};

    if (_badgeNumber != null) aps['badge'] = _badgeNumber;

    if (_soundFileName != null && !isLiveActivityPayload) {
      aps['sound'] = _soundFileName;
    } else if (_soundForCriticalAlert != null) {
      final sound = _soundForCriticalAlert!;
      aps['sound'] = {
        'critical': sound.critical,
        'name': sound.name,
        'volume': sound.volume,
      };
    }

    if (_categoryName != null) aps['category'] = _categoryName;
    if (_contentAvailable) aps['content-available'] = 1;
    if (_mutableContent) aps['mutable-content'] = 1;
    if (_threadId != null) aps['thread-id'] = _threadId;
    if (_targetContentId != null) aps['target-content-id'] = _targetContentId;
    if (_urlArguments != null) aps['url-args'] = List.of(_urlArguments!);
    if (_interruptionLevel != null) {
      aps['interruption-level'] = _interruptionLevel!.headerValue;
    }
    if (_relevanceScore != null) aps['relevance-score'] = _relevanceScore;
    if (_filterCriteria != null) aps['filter-criteria'] = _filterCriteria;
    if (_timestamp != null) aps['timestamp'] = _epochSeconds(_timestamp!);
    if (_event != null) aps['event'] = _event!.headerValue;
    if (_attributesType != null) aps['attributes-type'] = _attributesType;
    if (_attributes != null) aps['attributes'] = _attributes;
    if (_contentState != null) aps['content-state'] = _contentState;
    if (_inputPushToken) aps['input-push-token'] = 1;
    if (_inputPushChannel != null) aps['input-push-channel'] = _inputPushChannel;
    if (_dismissalDate != null) aps['dismissal-date'] = _epochSeconds(_dismissalDate!);
    if (_staleDate != null) aps['stale-date'] = _epochSeconds(_staleDate!);

    final alert = <String, Object?>{};

    if (_alertBody != null) alert['body'] = _alertBody;
    if (_alertTitle != null) alert['title'] = _alertTitle;
    if (_alertSubtitle != null) alert['subtitle'] = _alertSubtitle;
    if (_summaryArgument != null) alert['summary-arg'] = _summaryArgument;
    if (_summaryArgumentCount != null) {
      alert['summary-arg-count'] = _summaryArgumentCount;
    }

    if (_showActionButton) {
      if (_localizedActionButtonKey != null) {
        alert['action-loc-key'] = _localizedActionButtonKey;
      }
      if (_actionButtonLabel != null) alert['action'] = _actionButtonLabel;
    } else {
      alert['action-loc-key'] = null;
    }

    if (isLiveActivityPayload) {
      // ActivityKit alerts localize the title and body with nested
      // {"loc-key", "loc-args"} objects instead of the title-loc-key/loc-key
      // siblings regular notifications use.
      if (_localizedAlertTitleKey != null) {
        alert['title'] =
            _localizedText(_localizedAlertTitleKey!, _localizedAlertTitleArguments);
      }
      if (_localizedAlertKey != null) {
        alert['body'] = _localizedText(_localizedAlertKey!, _localizedAlertArguments);
      }
    } else {
      if (_localizedAlertKey != null) {
        alert['loc-key'] = _localizedAlertKey;
        if (_localizedAlertArguments != null &&
            _localizedAlertArguments!.isNotEmpty) {
          alert['loc-args'] = List.of(_localizedAlertArguments!);
        }
      }
      if (_localizedAlertTitleKey != null) {
        alert['title-loc-key'] = _localizedAlertTitleKey;
        if (_localizedAlertTitleArguments != null &&
            _localizedAlertTitleArguments!.isNotEmpty) {
          alert['title-loc-args'] = List.of(_localizedAlertTitleArguments!);
        }
      }
    }
    if (_localizedAlertSubtitleKey != null) {
      alert['subtitle-loc-key'] = _localizedAlertSubtitleKey;
      if (_localizedAlertSubtitleArguments != null &&
          _localizedAlertSubtitleArguments!.isNotEmpty) {
        alert['subtitle-loc-args'] = List.of(_localizedAlertSubtitleArguments!);
      }
    }

    if (_launchImageFileName != null) alert['launch-image'] = _launchImageFileName;
    if (_soundFileName != null && isLiveActivityPayload) {
      alert['sound'] = _soundFileName;
    }

    if (alert.length == 1 &&
        alert.containsKey('body') &&
        _preferStringRepresentationForAlerts) {
      aps['alert'] = alert['body'];
    } else if (alert.isNotEmpty) {
      aps['alert'] = alert;
    }

    return {'aps': aps, ..._customProperties};
  }
}
