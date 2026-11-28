/// Hosts, ports and default durations for APNs clients.
library;

/// The hostname for the production APNs gateway.
const productionApnsHost = 'api.push.apple.com';

/// The hostname for the development (sandbox) APNs gateway.
const developmentApnsHost = 'api.sandbox.push.apple.com';

/// The default (HTTPS) port for communication with the APNs gateway.
const defaultApnsPort = 443;

/// An alternative port for communication with the APNs gateway. Apple allows
/// port 2197 so that APNs traffic can be allowed through a firewall that
/// otherwise blocks HTTPS traffic.
const alternateApnsPort = 2197;

/// The development host for managing broadcast channels (Live Activities, iOS 18+).
const developmentChannelManagementHost = 'api-manage-broadcast.sandbox.push.apple.com';

/// The port of [developmentChannelManagementHost].
const developmentChannelManagementPort = 2195;

/// The production host for managing broadcast channels (Live Activities, iOS 18+).
const productionChannelManagementHost = 'api-manage-broadcast.push.apple.com';

/// The port of [productionChannelManagementHost].
const productionChannelManagementPort = 2196;

/// The default idle time after which a client closes a connection (which may be
/// reopened later).
const defaultCloseAfterIdle = Duration(seconds: 60);

/// The default lifetime of authentication tokens for token-based authentication.
/// APNs treats tokens as expired after 60 minutes and rejects refreshes more
/// frequent than every 20 minutes; 50 minutes sits safely between the two.
const defaultTokenExpiration = Duration(minutes: 50);

/// The default lifetime of notifications created with `SimpleApnsPushNotification`:
/// one day.
const defaultExpirationPeriod = Duration(days: 1);
