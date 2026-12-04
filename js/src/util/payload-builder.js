/** How urgently a notification should interrupt the user (iOS 15+). */
export const InterruptionLevel = {
    PASSIVE: "passive",
    ACTIVE: "active",
    TIME_SENSITIVE: "time-sensitive",
    CRITICAL: "critical",
};
/** The kind of update a Live Activity notification carries. */
export const LiveActivityEvent = {
    START: "start",
    UPDATE: "update",
    END: "end",
};
export const DEFAULT_SOUND_FILENAME = "default";
const APS_KEY = "aps";
const epochSeconds = (date) => Math.floor(date.getTime() / 1000);
const localizedText = (key, args) => args !== null ? { "loc-key": key, "loc-args": [...args] } : { "loc-key": key };
/**
 * Builds APNs payloads (JSON strings) for push notifications. Inspired by Pushy's `ApnsPayloadBuilder`.
 *
 * @see https://developer.apple.com/documentation/usernotifications/generating-a-remote-notification
 */
export class ApnsPayloadBuilder {
    alertBody = null;
    localizedAlertKey = null;
    localizedAlertArguments = null;
    alertTitle = null;
    localizedAlertTitleKey = null;
    localizedAlertTitleArguments = null;
    alertSubtitle = null;
    localizedAlertSubtitleKey = null;
    localizedAlertSubtitleArguments = null;
    launchImageFileName = null;
    showActionButton = true;
    actionButtonLabel = null;
    localizedActionButtonKey = null;
    badgeNumber = null;
    soundFileName = null;
    soundForCriticalAlert = null;
    categoryName = null;
    contentAvailable = false;
    mutableContent = false;
    threadId = null;
    targetContentId = null;
    summaryArgument = null;
    summaryArgumentCount = null;
    interruptionLevel = null;
    relevanceScore = null;
    filterCriteria = null;
    urlArguments = null;
    customProperties = new Map();
    preferStringRepresentationForAlerts = false;
    event = null;
    timestamp = null;
    dismissalDate = null;
    staleDate = null;
    attributesType = null;
    attributes = null;
    contentState = null;
    inputPushToken = false;
    inputPushChannel = null;
    /**
     * When `true`, an alert with nothing but a body is written as a plain string (`"alert": "body"`) rather than a
     * dictionary. Off by default.
     */
    setPreferStringRepresentationForAlerts(prefer) {
        this.preferStringRepresentationForAlerts = prefer;
        return this;
    }
    /** Sets the literal text of the alert message. */
    setAlertBody(alertBody) {
        this.alertBody = alertBody;
        return this;
    }
    /** Sets the key of a localized alert message in the app's bundle, plus format arguments. */
    setLocalizedAlertMessage(localizedAlertKey, ...alertArguments) {
        this.localizedAlertKey = localizedAlertKey;
        this.localizedAlertArguments = alertArguments.length > 0 ? alertArguments : null;
        return this;
    }
    setAlertTitle(alertTitle) {
        this.alertTitle = alertTitle;
        return this;
    }
    setLocalizedAlertTitle(localizedAlertTitleKey, ...alertTitleArguments) {
        this.localizedAlertTitleKey = localizedAlertTitleKey;
        this.localizedAlertTitleArguments = alertTitleArguments.length > 0 ? alertTitleArguments : null;
        return this;
    }
    setAlertSubtitle(alertSubtitle) {
        this.alertSubtitle = alertSubtitle;
        return this;
    }
    setLocalizedAlertSubtitle(localizedAlertSubtitleKey, ...alertSubtitleArguments) {
        this.localizedAlertSubtitleKey = localizedAlertSubtitleKey;
        this.localizedAlertSubtitleArguments = alertSubtitleArguments.length > 0 ? alertSubtitleArguments : null;
        return this;
    }
    setLaunchImageFileName(launchImageFileName) {
        this.launchImageFileName = launchImageFileName;
        return this;
    }
    /** Whether the alert should show an action button. `true` by default. */
    setShowActionButton(showActionButton) {
        this.showActionButton = showActionButton;
        return this;
    }
    /** Sets the literal label of the action button. Clears any localized action button key. */
    setActionButtonLabel(action) {
        this.actionButtonLabel = action;
        this.localizedActionButtonKey = null;
        return this;
    }
    /** Sets the localized key of the action button label. Clears any literal action button label. */
    setLocalizedActionButtonKey(localizedActionButtonKey) {
        this.localizedActionButtonKey = localizedActionButtonKey;
        this.actionButtonLabel = null;
        return this;
    }
    /** Sets the number on the app icon's badge. `0` removes the badge; `null` leaves it unchanged. */
    setBadgeNumber(badgeNumber) {
        this.badgeNumber = badgeNumber;
        return this;
    }
    setCategoryName(categoryName) {
        this.categoryName = categoryName;
        return this;
    }
    setSound(soundFileName, isCriticalAlert, soundVolume) {
        if (isCriticalAlert === undefined || soundVolume === undefined) {
            this.soundFileName = soundFileName;
            this.soundForCriticalAlert = null;
            return this;
        }
        if (soundFileName == null) {
            throw new TypeError("Sound file name must not be null.");
        }
        if (!(soundVolume >= 0 && soundVolume <= 1)) {
            throw new RangeError("Sound volume must be between 0.0 and 1.0 (inclusive).");
        }
        this.soundFileName = null;
        this.soundForCriticalAlert = { critical: isCriticalAlert ? 1 : 0, name: soundFileName, volume: soundVolume };
        return this;
    }
    /** Marks the notification as a background update (`content-available: 1`). */
    setContentAvailable(contentAvailable) {
        this.contentAvailable = contentAvailable;
        return this;
    }
    /** Lets a notification service extension modify the notification (`mutable-content: 1`). */
    setMutableContent(mutableContent) {
        this.mutableContent = mutableContent;
        return this;
    }
    setThreadId(threadId) {
        this.threadId = threadId;
        return this;
    }
    setTargetContentId(targetContentId) {
        this.targetContentId = targetContentId;
        return this;
    }
    setSummaryArgument(summaryArgument) {
        this.summaryArgument = summaryArgument;
        return this;
    }
    setSummaryArgumentCount(summaryArgumentCount) {
        if (summaryArgumentCount != null && summaryArgumentCount < 1) {
            throw new RangeError("Summary argument count must be positive.");
        }
        this.summaryArgumentCount = summaryArgumentCount;
        return this;
    }
    setInterruptionLevel(interruptionLevel) {
        this.interruptionLevel = interruptionLevel;
        return this;
    }
    /** Sets how the system ranks the notification in the notification summary, from 0 to 1. */
    setRelevanceScore(relevanceScore) {
        if (relevanceScore != null && Number.isNaN(relevanceScore)) {
            throw new RangeError(`Relevance score must be a number, but was actually ${relevanceScore}`);
        }
        this.relevanceScore = relevanceScore;
        return this;
    }
    /**
     * Sets the `filter-criteria` key: criteria the system evaluates to determine whether it displays the
     * notification in the person's current Focus.
     *
     * @see https://developer.apple.com/documentation/appintents/setfocusfilterintent
     */
    setFilterCriteria(filterCriteria) {
        this.filterCriteria = filterCriteria;
        return this;
    }
    setUrlArguments(...args) {
        const [first] = args;
        this.urlArguments = Array.isArray(first) ? [...first] : first === null ? null : args;
        return this;
    }
    /**
     * Adds a custom, top-level property to the payload. Values are serialized with `JSON.stringify`.
     *
     * @throws TypeError if `key` is `aps`, which is reserved
     */
    addCustomProperty(key, value) {
        if (key === APS_KEY) {
            throw new TypeError("Custom property key must not be aps");
        }
        this.customProperties.set(key, value);
        return this;
    }
    /** Sets the type of the Live Activity attributes for push-to-start Live Activities. */
    setAttributesType(attributesType) {
        this.attributesType = attributesType;
        return this;
    }
    /** Sets the attributes of a push-to-start Live Activity. */
    setAttributes(attributes) {
        this.attributes = attributes;
        return this;
    }
    /** Sets the content state of a Live Activity. */
    setContentState(contentState) {
        this.contentState = contentState;
        return this;
    }
    /**
     * For Live Activity `start` events (iOS 18+): asks the system to create an update push token for the new Live
     * Activity (`"input-push-token": 1`).
     */
    setInputPushToken(inputPushToken) {
        this.inputPushToken = inputPushToken;
        return this;
    }
    /**
     * For Live Activity `start` events (iOS 18+): subscribes the new Live Activity to a broadcast channel
     * (`"input-push-channel"`).
     */
    setInputPushChannel(channelId) {
        this.inputPushChannel = channelId;
        return this;
    }
    /**
     * Sets the Live Activity event. Setting one makes this a Live Activity payload: the sound moves into the alert, and
     * localized titles and bodies are written as `{"loc-key", "loc-args"}` objects, as ActivityKit expects.
     * `LiveActivityPayloadBuilder` is a stricter alternative for Live Activities.
     */
    setEvent(event) {
        this.event = event;
        return this;
    }
    /** Sets the time at which a Live Activity update was generated. */
    setTimestamp(timestamp) {
        this.timestamp = timestamp;
        return this;
    }
    /** Sets the time at which an ended Live Activity is removed from the Lock Screen. */
    setDismissalDate(dismissalDate) {
        this.dismissalDate = dismissalDate;
        return this;
    }
    /** Sets the time at which a Live Activity becomes stale. */
    setStaleDate(staleDate) {
        this.staleDate = staleDate;
        return this;
    }
    /** Builds the payload as a JSON string, or with a custom serializer. */
    build(serialize = JSON.stringify) {
        return serialize(this.buildPayloadObject());
    }
    /** Builds an MDM payload with the given push magic value; all other properties are ignored. */
    buildMdmPayload(pushMagicValue, serialize = JSON.stringify) {
        return serialize({ mdm: pushMagicValue });
    }
    buildPayloadObject() {
        const isLiveActivityPayload = this.event !== null;
        const aps = {};
        if (this.badgeNumber !== null)
            aps["badge"] = this.badgeNumber;
        if (this.soundFileName !== null && !isLiveActivityPayload) {
            aps["sound"] = this.soundFileName;
        }
        else if (this.soundForCriticalAlert !== null) {
            aps["sound"] = { ...this.soundForCriticalAlert };
        }
        if (this.categoryName !== null)
            aps["category"] = this.categoryName;
        if (this.contentAvailable)
            aps["content-available"] = 1;
        if (this.mutableContent)
            aps["mutable-content"] = 1;
        if (this.threadId !== null)
            aps["thread-id"] = this.threadId;
        if (this.targetContentId !== null)
            aps["target-content-id"] = this.targetContentId;
        if (this.urlArguments !== null)
            aps["url-args"] = [...this.urlArguments];
        if (this.interruptionLevel !== null)
            aps["interruption-level"] = this.interruptionLevel;
        if (this.relevanceScore !== null)
            aps["relevance-score"] = this.relevanceScore;
        if (this.filterCriteria !== null)
            aps["filter-criteria"] = this.filterCriteria;
        if (this.timestamp !== null)
            aps["timestamp"] = epochSeconds(this.timestamp);
        if (this.event !== null)
            aps["event"] = this.event;
        if (this.attributesType !== null)
            aps["attributes-type"] = this.attributesType;
        if (this.attributes !== null)
            aps["attributes"] = this.attributes;
        if (this.contentState !== null)
            aps["content-state"] = this.contentState;
        if (this.inputPushToken)
            aps["input-push-token"] = 1;
        if (this.inputPushChannel !== null)
            aps["input-push-channel"] = this.inputPushChannel;
        if (this.dismissalDate !== null)
            aps["dismissal-date"] = epochSeconds(this.dismissalDate);
        if (this.staleDate !== null)
            aps["stale-date"] = epochSeconds(this.staleDate);
        const alert = {};
        if (this.alertBody !== null)
            alert["body"] = this.alertBody;
        if (this.alertTitle !== null)
            alert["title"] = this.alertTitle;
        if (this.alertSubtitle !== null)
            alert["subtitle"] = this.alertSubtitle;
        if (this.summaryArgument !== null)
            alert["summary-arg"] = this.summaryArgument;
        if (this.summaryArgumentCount !== null)
            alert["summary-arg-count"] = this.summaryArgumentCount;
        if (this.showActionButton) {
            if (this.localizedActionButtonKey !== null)
                alert["action-loc-key"] = this.localizedActionButtonKey;
            if (this.actionButtonLabel !== null)
                alert["action"] = this.actionButtonLabel;
        }
        else {
            alert["action-loc-key"] = null;
        }
        if (isLiveActivityPayload) {
            // ActivityKit alerts localize the title and body with nested {"loc-key", "loc-args"} objects instead of the
            // title-loc-key/loc-key siblings regular notifications use.
            if (this.localizedAlertTitleKey !== null) {
                alert["title"] = localizedText(this.localizedAlertTitleKey, this.localizedAlertTitleArguments);
            }
            if (this.localizedAlertKey !== null) {
                alert["body"] = localizedText(this.localizedAlertKey, this.localizedAlertArguments);
            }
        }
        else {
            if (this.localizedAlertKey !== null) {
                alert["loc-key"] = this.localizedAlertKey;
                if (this.localizedAlertArguments !== null)
                    alert["loc-args"] = [...this.localizedAlertArguments];
            }
            if (this.localizedAlertTitleKey !== null) {
                alert["title-loc-key"] = this.localizedAlertTitleKey;
                if (this.localizedAlertTitleArguments !== null)
                    alert["title-loc-args"] = [...this.localizedAlertTitleArguments];
            }
        }
        if (this.localizedAlertSubtitleKey !== null) {
            alert["subtitle-loc-key"] = this.localizedAlertSubtitleKey;
            if (this.localizedAlertSubtitleArguments !== null) {
                alert["subtitle-loc-args"] = [...this.localizedAlertSubtitleArguments];
            }
        }
        if (this.launchImageFileName !== null)
            alert["launch-image"] = this.launchImageFileName;
        if (this.soundFileName !== null && isLiveActivityPayload)
            alert["sound"] = this.soundFileName;
        const alertKeys = Object.keys(alert);
        if (alertKeys.length === 1 && alertKeys[0] === "body" && this.preferStringRepresentationForAlerts) {
            aps["alert"] = alert["body"];
        }
        else if (alertKeys.length > 0) {
            aps["alert"] = alert;
        }
        const payload = { aps };
        for (const [key, value] of this.customProperties) {
            payload[key] = value;
        }
        return payload;
    }
}
