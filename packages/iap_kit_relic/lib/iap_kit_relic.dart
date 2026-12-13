/// Relic 2 HTTP server adapter for `iap_kit_server`.
library;

export 'src/relic_adapter.dart'
    show
        IapKitRelic,
        bearerTokenAuthenticator,
        handleRelicIapRequest,
        iapKitRelicHandler;
